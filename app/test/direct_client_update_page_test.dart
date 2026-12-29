// 原生用戶端「客户端更新」區塊直連 GitHub 的畫面行為：關閉開發環境後立即檢查新頻道、開發版缺設定時的提示。
import 'dart:convert';

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:tap_code/logic/backend_info.dart' show BackendInfo;
import 'package:tap_code/logic/compat.dart' show debugOwnClientRepo;
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/logic/update.dart' show ClientRelease;
import 'package:tap_code/pages/session/topbar.dart' show UpdateDot;
import 'package:tap_code/pages/sidebar_notices.dart' show SettingsUpdateHint, SidebarVersion;
import 'package:tap_code/pages/settings/settings.dart' show SettingsScope, SettingsScroll;
import 'package:tap_code/pages/settings/update_page.dart';
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild, debugClientVersion, updateFeedOf;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';

import 'login_test.dart' show phone, wrap;
import 'settings_test.dart' show FakeWorkspace, open, openCoreTab, tapText;
import 'test_now.dart';

Map<String, Object?> _androidRelease(String ver, int build, {String repo = 'tapaixx/Tap-Code'}) {
  final tag = 'app-$ver';
  final name = 'Tap-Code-$ver-android-arm64.apk';
  final base = 'https://github.com/$repo/releases/download/$tag';
  return {
    'id': build,
    'tag_name': tag,
    'draft': false,
    'prerelease': ver.contains('-'),
    'html_url': 'https://github.com/$repo/releases/tag/$tag',
    'body': '',
    'assets': [
      {
        'id': build * 10 + 1,
        'name': name,
        'size': 1024,
        'label': '$name (build $build)',
        'browser_download_url': '$base/$name',
      },
      {'id': build * 10 + 2, 'name': '$name.sha256', 'size': 64, 'browser_download_url': '$base/$name.sha256'},
    ],
  };
}

class _MockHttpClient extends http.BaseClient {
  _MockHttpClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _handler(request);
}

http.StreamedResponse _json(http.BaseRequest request, Object? body, {int status = 200}) => http.StreamedResponse(
  Stream.value(utf8.encode(jsonEncode(body))),
  status,
  request: request,
  headers: {'content-type': 'application/json'},
);

/// 私有倉 example/tap-code：沒帶權杖回 404，帶權杖回較新的開發版。
_MockHttpClient _privateRepo(List<http.BaseRequest> requests) => _MockHttpClient((request) async {
  requests.add(request);
  if (request.headers['Authorization'] == null) return _json(request, {'message': 'Not Found'}, status: 404);
  return _json(request, [_androidRelease('dev-0.2.2', 520, repo: 'example/tap-code')]);
});

ClientRelease _apk(String ver, int build, {int? clientApiLevel, int? minCoreLevel, String? minCoreVersion}) =>
    ClientRelease(
      platform: 'android',
      build: build,
      version: ver,
      channel: 'stable',
      name: 'Tap-Code-$ver-android-arm64.apk',
      url: 'https://github.com/tapaixx/Tap-Code/releases/download/app-$ver/Tap-Code-$ver-android-arm64.apk',
      clientApiLevel: clientApiLevel,
      minCoreLevel: minCoreLevel,
      minCoreVersion: minCoreVersion,
    );

/// 灌入正式版頻道的檢查結果，並讓工作區的那一台（[space]）回報指定的相容等級。
Future<void> _seedCompat(
  WidgetTester tester,
  FakeWorkspace workspace, {
  required ClientRelease top,
  List<ClientRelease> older = const [],
  required Map<String, Object?> compat,
}) async {
  DirectClientUpdater.debugSeedChannel(
    'stable',
    DirectClientChannelSnapshot(
      channel: 'stable',
      checkedAt: testNow,
      clients: {'android': top},
      olderClients: {'android': older},
    ),
  );
  workspace.space.info = BackendInfo.fromJson({
    'backendId': 'b1',
    'host': '本机',
    'version': '0.9',
    'compat': compat,
    'agents': const [],
    'capabilities': const {},
  });
  workspace.notifyListeners();
  await tester.pumpAndSettle();
}

Future<void> _pumpClientSection(WidgetTester tester, {required Prefs prefs, required Servers servers}) async {
  await phone(tester);
  await tester.pumpWidget(
    wrap(
      SettingsScroll(
        child: ClientAboutPage(prefs: prefs, servers: servers, standalone: true),
      ),
      Brightness.light,
    ),
  );
  await tester.pumpAndSettle();
}

/// 當成 Android 原生用戶端（build 400、正式版 0.1）；平台覆寫要在測試本體結束前換回，框架會檢查。
void _android({String version = '0.1'}) {
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  debugClientBuild = '400';
  debugClientVersion = version;
  addTearDown(() {
    DirectClientUpdater.debugReset();
    debugDefaultTargetPlatformOverride = null;
    debugClientBuild = null;
    debugClientVersion = null;
  });
}

void main() {
  testWidgets('开发版频道下关闭「启用开发环境」：切换至正式版并立即显示正式版的检查结果', (tester) async {
    _android();
    final calls = <String>[];
    DirectClientUpdater.debugSetFetcher(({required channel, required repo, token}) async {
      calls.add(channel);
      return (
        releases: channel == 'dev'
            ? [_androidRelease('dev-0.1.5', 420, repo: 'example/tap-code')]
            : [_androidRelease('0.2', 450)],
        metaByVersion: const <String, Map<String, dynamic>>{},
      );
    });
    final prefs = Prefs.memory({
      'clientDevEnabled': true,
      'clientDevRepo': 'example/tap-code',
      'clientUpdateChannel': 'dev',
    });
    final servers = Servers(MemoryStore(null, null, 'ghp_dev'));
    await servers.load();

    await _pumpClientSection(tester, prefs: prefs, servers: servers);
    expect(calls, ['dev']);

    await tapText(tester, '启用开发环境');
    expect(prefs.clientDevEnabled, isFalse);
    expect(prefs.clientUpdateChannel, 'stable');
    expect(calls, ['dev', 'stable']);
    expect(find.text('客户端有新版本 正式版 0.2'), findsOneWidget);
    expect(find.text('尚未检查'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    servers.dispose();
    prefs.dispose();
  });

  testWidgets('开发版构建没有令牌：客户端更新区块提示填写访问令牌，填写后检查内置仓库', (tester) async {
    _android(version: 'dev-0.2.1');
    debugOwnClientRepo = 'example/tap-code';
    addTearDown(() => debugOwnClientRepo = null);
    final requests = <http.BaseRequest>[];
    DirectClientUpdater.debugSetHttpClientFactory(() => _privateRepo(requests));
    final prefs = Prefs.memory();
    final store = MemoryStore();
    final servers = Servers(store);
    await servers.load();

    await _pumpClientSection(tester, prefs: prefs, servers: servers);
    expect(requests, hasLength(1));
    expect(find.textContaining('开发版构建默认从 example/tap-code 获取客户端开发版'), findsOneWidget);
    expect(find.text('读取开发版仓库 example/tap-code 需要 GitHub 访问令牌。请填写访问令牌后重新检查，或切换至正式版、预览版。'), findsOneWidget);
    expect(find.text('尚未检查'), findsNothing);

    await tapText(tester, '填写访问令牌');
    final repoField = tester.widget<EditableText>(
      find.descendant(of: find.bySemanticsLabel('私有仓库地址'), matching: find.byType(EditableText)),
    );
    expect(repoField.controller.text, 'example/tap-code');
    await tester.enterText(
      find.descendant(of: find.bySemanticsLabel('GitHub 访问令牌'), matching: find.byType(EditableText)),
      'ghp_dev_build_token',
    );
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await tapText(tester, '保存配置');

    expect(await store.loadClientDevToken(), 'ghp_dev_build_token');
    expect(requests.last.headers['Authorization'], 'Bearer ghp_dev_build_token');
    expect(find.textContaining('需要 GitHub 访问令牌'), findsNothing);
    expect(find.text('客户端有新版本 开发版 0.2.2'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    servers.dispose();
    prefs.dispose();
  });

  testWidgets('开发版缺少访问令牌时侧栏设置键不亮小点（小点只表示有新版本），由设置页说明要配置什么', (tester) async {
    _android(version: 'dev-0.2.1');
    debugOwnClientRepo = 'example/tap-code';
    addTearDown(() => debugOwnClientRepo = null);
    final requests = <http.BaseRequest>[];
    DirectClientUpdater.debugSetHttpClientFactory(() => _privateRepo(requests));
    final prefs = Prefs.memory();
    DirectClientUpdater.instance.attach(prefs: prefs, store: MemoryStore());

    await phone(tester);
    await tester.pumpWidget(
      wrap(
        Center(
          child: SettingsUpdateHint(
            feed: null,
            builder: (label) => Semantics(label: label, child: const SizedBox(width: 38, height: 38)),
          ),
        ),
        Brightness.light,
      ),
    );
    expect(find.byType(UpdateDot), findsNothing);
    expect(find.bySemanticsLabel('设置'), findsOneWidget);

    await DirectClientUpdater.instance.checkIfStale();
    await tester.pumpAndSettle();
    expect(find.byType(UpdateDot), findsNothing);
    expect(find.bySemanticsLabel('设置'), findsOneWidget);
    expect(DirectClientUpdater.instance.setupNotice, '开发版更新需要访问令牌');

    await tester.pumpWidget(const SizedBox());
    prefs.dispose();
  });

  testWidgets('客户端太旧时兼容提醒写明执行内核要求更新的客户端、建议切换频道，不推荐不兼容的旧版', (tester) async {
    _android();
    final opened = await open(tester, desktop: true, section: SectionId.about);
    await _seedCompat(
      tester,
      opened.workspace,
      top: _apk('0.3', 450, clientApiLevel: 2, minCoreLevel: 1),
      older: [_apk('0.2', 420)],
      compat: {'coreApiLevel': 5, 'minClientLevel': 3, 'minClientVersion': '0.5', 'channel': 'stable'},
    );

    expect(
      find.text('「本机」的执行内核要求客户端 0.5 及以上，该频道最新的客户端 正式版 0.3 仍不兼容。请切换至其他客户端更新频道获取更新的客户端，或等待发布兼容的版本。'),
      findsOneWidget,
    );
    expect(find.textContaining('建议先更新'), findsNothing);
    expect(find.text('前往更新执行内核'), findsNothing);
    expect(find.textContaining('下方已优先选择'), findsNothing);
  });

  testWidgets('执行内核太旧时兼容提醒写明是哪一台，并推荐两个方向都相容的旧版', (tester) async {
    _android();
    final opened = await open(tester, desktop: true, section: SectionId.about);
    await _seedCompat(
      tester,
      opened.workspace,
      top: _apk('0.3', 450, clientApiLevel: 2, minCoreLevel: 4, minCoreVersion: '0.8'),
      older: [_apk('0.2', 420, clientApiLevel: 1, minCoreLevel: 1)],
      compat: {'coreApiLevel': 2, 'minClientLevel': 1, 'channel': 'stable'},
    );

    expect(find.text('客户端 正式版 0.3 需要执行内核 0.8 及以上，「本机」的执行内核尚不兼容，建议先更新该执行内核。'), findsOneWidget);
    expect(find.text('前往更新执行内核'), findsOneWidget);
    expect(find.text('下方已优先选择当前执行内核可兼容的版本：正式版 0.2。'), findsOneWidget);
  });

  /// 執行內核太舊（最新版要求執行內核 0.8）：相容提醒帶「前往更新执行内核」。
  Future<void> seedCoreTooOld(WidgetTester tester, FakeWorkspace workspace) => _seedCompat(
    tester,
    workspace,
    top: _apk('0.3', 450, clientApiLevel: 2, minCoreLevel: 4, minCoreVersion: '0.8'),
    older: [_apk('0.2', 420, clientApiLevel: 1, minCoreLevel: 1)],
    compat: {'coreApiLevel': 2, 'minClientLevel': 1, 'channel': 'stable'},
  );

  testWidgets('经中转查看其他服务器时，「前往更新执行内核」先回到不兼容的根服务器再切到执行内核', (tester) async {
    _android();
    final opened = await open(tester, desktop: true, section: SectionId.about);
    final controller = SettingsScope.read(tester.element(find.byType(ClientAboutPage)));
    controller.pick('r1');
    await tester.pumpAndSettle();
    expect(controller.viewingRelay, isTrue);
    await seedCoreTooOld(tester, opened.workspace);

    await tapText(tester, '前往更新执行内核');
    expect(controller.viewingRelay, isFalse);
    final scope = tester.getRect(find.textContaining('影响此服务器的所有设备与会话'));
    expect(scope.top, inInclusiveRange(0, 860));
    expect(find.byType(ClientAboutPage), findsNothing);
  });

  testWidgets('管理目标选了其他服务器时，「前往更新执行内核」把管理目标换回不兼容的那一台', (tester) async {
    _android();
    final opened = await open(tester, desktop: true, section: SectionId.about);
    final controller = SettingsScope.read(tester.element(find.byType(ClientAboutPage)));
    await controller.servers.add(
      const Server(id: 'b2', name: '备用机', address: 'http://fake', token: 't2', device: 'd2'),
      remember: true,
    );
    await tester.pumpAndSettle();

    await openCoreTab(tester);
    await tester.ensureVisible(find.bySemanticsLabel('选择管理目标：本机'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('选择管理目标：本机'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('备用机').last);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('选择管理目标：备用机'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('update-tab:client')));
    await tester.pumpAndSettle();
    await seedCoreTooOld(tester, opened.workspace);
    await tapText(tester, '前往更新执行内核');
    expect(find.bySemanticsLabel('选择管理目标：本机'), findsOneWidget);
    expect(find.bySemanticsLabel('选择管理目标：备用机'), findsNothing);
  });

  testWidgets('「前往更新执行内核」指向经中转连接的那一台时，改为查看那一台并直接显示执行内核标签页', (tester) async {
    _android();
    await open(tester, desktop: true, section: SectionId.about);
    final page = find.byType(ClientAboutPage);
    final controller = SettingsScope.read(tester.element(page));
    expect(controller.viewingRelay, isFalse);

    tester.widget<ClientAboutPage>(page).onOpenCoreUpdate!('r1');
    await tester.pumpAndSettle();
    expect(controller.viewed, 'r1');
    expect(find.byType(ClientAboutPage), findsNothing);
    expect(find.textContaining('影响此服务器的所有设备与会话'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('只有执行内核有新版本时先显示执行内核，标签带小点；切换标签页保留未保存的输入', (tester) async {
    _android();
    Object? handler(String method, String path, Object? _) => switch ((method, path)) {
      ('GET', '/system/update/summary') => {
        'available': true,
        'version': '0.4.1',
        'latest': {'version': '0.4.2', 'channel': 'stable', 'size': 9437184, 'newer': true, 'restart': true},
        'download': {'state': 'idle'},
      },
      _ => null,
    };
    // 会话栏已读到更新摘要，打开设置时直接照它决定先看哪一页。
    await open(
      tester,
      desktop: true,
      section: SectionId.update,
      extra: handler,
      prepare: (workspace) async {
        final feed = updateFeedOf(workspace.space.api, backendId: workspace.space.server.id);
        await feed.refresh();
      },
    );
    expect(find.byKey(const ValueKey('update-tab-dot:core')), findsOneWidget);
    expect(find.byKey(const ValueKey('update-tab-dot:client')), findsNothing);
    expect(find.textContaining('影响此服务器的所有设备与会话'), findsOneWidget);
    expect(find.byType(ClientAboutPage), findsNothing);

    await tester.tap(find.byKey(const ValueKey('update-tab:client')));
    await tester.pumpAndSettle();
    expect(find.byType(ClientAboutPage), findsOneWidget);
    await tapText(tester, '启用开发环境');
    final repo = find.descendant(of: find.bySemanticsLabel('私有仓库地址'), matching: find.byType(EditableText));
    await tester.enterText(repo, 'me/private');
    await openCoreTab(tester);
    expect(repo, findsNothing);
    await tester.ensureVisible(find.byKey(const ValueKey('update-tab:client')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('update-tab:client')));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(repo).controller.text, 'me/private');
  });

  testWidgets('会话栏的版本号只写版本号，读屏名称带频道，点击打开「版本与更新」', (tester) async {
    _android(version: 'dev-0.2.1');
    var opened = 0;
    await phone(tester);
    await tester.pumpWidget(wrap(Center(child: SidebarVersion(info: null, onTap: () => opened++)), Brightness.light));
    expect(find.text('0.2.1'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('客户端版本 开发版 0.2.1，查看版本与更新'));
    expect(opened, 1);
  });

  testWidgets('侧栏设置键的新版本提示与设置页同一套相容判定：执行内核太旧时改提示相容的旧版，等级变化时即时更新', (tester) async {
    _android();
    final workspace = FakeWorkspace(Servers(MemoryStore()));
    final prefs = Prefs.memory();
    DirectClientUpdater.instance.attach(prefs: prefs, store: MemoryStore());
    DirectClientUpdater.instance.watchWorkspace(workspace);
    DirectClientUpdater.debugSeedChannel(
      'stable',
      DirectClientChannelSnapshot(
        channel: 'stable',
        checkedAt: testNow,
        clients: {'android': _apk('0.3', 450, clientApiLevel: 2, minCoreLevel: 4, minCoreVersion: '0.8')},
        olderClients: {
          'android': [_apk('0.2', 420, clientApiLevel: 1, minCoreLevel: 1)],
        },
      ),
    );

    await phone(tester);
    await tester.pumpWidget(
      wrap(
        Center(
          child: SettingsUpdateHint(
            feed: null,
            builder: (label) => Semantics(label: label, child: const SizedBox(width: 38, height: 38)),
          ),
        ),
        Brightness.light,
      ),
    );
    // 还没读到执行内核的 /info：无从判定，照最新版提示。
    expect(find.bySemanticsLabel('设置（客户端有新版本 正式版 0.3）'), findsOneWidget);

    BackendInfo info(Map<String, Object?> compat) => BackendInfo.fromJson({
      'backendId': 'b1',
      'host': '本机',
      'version': '0.4',
      'compat': compat,
      'agents': const [],
      'capabilities': const {},
    });

    // 执行内核太旧：与设置页一样改提示相容的 0.2。
    workspace.space.info = info({'coreApiLevel': 2, 'minClientLevel': 1});
    workspace.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('设置（客户端有新版本 正式版 0.2）'), findsOneWidget);
    final settingsRelease = DirectClientUpdater.instance.noticeRelease(
      knownServers: knownCompatServersOf(workspace),
      isServerIncompatible: false,
    );
    expect(settingsRelease?.version, '0.2');

    // 执行内核要求更新的客户端：该频道没有相容的版本，不亮小点。
    workspace.space.info = info({'coreApiLevel': 5, 'minClientLevel': 3});
    workspace.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(UpdateDot), findsNothing);
    expect(find.bySemanticsLabel('设置'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    prefs.dispose();
    workspace.dispose();
  });

  for (final inFile in [true, false]) {
    testWidgets(inFile ? '钥匙串无法使用、令牌存在文件里时，开发环境表单照实说明未加密保存在本机文件中' : '令牌存在系统安全存储时，开发环境表单说明加密保存', (tester) async {
      _android(version: 'dev-0.2.1');
      debugOwnClientRepo = 'example/tap-code';
      addTearDown(() => debugOwnClientRepo = null);
      DirectClientUpdater.debugSetHttpClientFactory(() => _privateRepo([]));
      final prefs = Prefs.memory();
      final servers = Servers(MemoryStore()..inFile = inFile);
      await servers.load();

      await _pumpClientSection(tester, prefs: prefs, servers: servers);
      await tapText(tester, '填写访问令牌');
      expect(
        find.text('当前安装包无法使用系统钥匙串，令牌以未加密形式保存在本机应用数据目录的文件中，仅当前系统用户可读取；不回显，且不会用于正式版或预览版。'),
        inFile ? findsOneWidget : findsNothing,
      );
      expect(find.text('令牌加密保存在本机的系统安全存储中，不回显，且不会用于正式版或预览版。'), inFile ? findsNothing : findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });
  }
}
