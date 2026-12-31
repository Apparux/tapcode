// 設定（lib/pages/settings/）：手機上一層一層推入、電腦上的兩欄；截圖跟網頁端量的 settings 情境比（app/tool/spec/measure.mjs：
// 第一層、外观、改了一項之後的保存列，手機淺色與深色；電腦的兩欄）。點了發生什麼（草稿與保存、關閉前問、伺服器與裝置
// 的操作）照假的後端收到的請求與偏好比。
import 'dart:async' show Completer, unawaited;
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/semantics.dart' show SemanticsAction, SemanticsFlag;
import 'package:flutter/services.dart' show LogicalKeyboardKey, TextInputAction;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/compat.dart' show debugOwnClientChannel;
import 'package:tap_code/logic/servers.dart';
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/logic/update.dart' show migrateImpact, migrateNote;
import 'package:tap_code/pages/settings/parts.dart' show SettingsSeg;
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/platform/open_url.dart' show urlLauncher;
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild, debugClientVersion;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'field_semantics.dart';
import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone, wrap;
import 'plugins_fixture.dart';
import 'test_now.dart';

int get _now => testNow;

/// 假的 `/info`（本機後端的資訊）；[capabilities] 併進能力清單（別的測試檔要打開某一項時給，例如通知渠道）。
Map<String, Object?> fakeInfo({Map<String, Object?> capabilities = const {}}) {
  final info = {
    'backendId': 'b1',
    'host': 'VM-08ad1a43-912f-465e-83c4-779fdf43a446',
    'name': null,
    'icon': null,
    'version': null,
    'web': {'commit': 'dc6a7a30b4ca'},
    'user': {'name': 'root', 'root': true},
    'system': {'os': 'linux', 'arch': 'x86_64'},
    'agents': [
      {'id': 'claude', 'name': 'Claude Code', 'available': true, 'executable': '/usr/bin/claude'},
      {'id': 'codex', 'name': 'Codex', 'available': true, 'executable': '/usr/bin/codex'},
      {'id': 'shell', 'name': '终端', 'available': true, 'executable': '/bin/bash'},
    ],
    'capabilities': {
      'devices': true,
      'pairing': true,
      'prices': true,
      'agentPaths': true,
      'agentChecks': true,
      'agentRelease': true,
      'agentAdd': true,
      'agentInstall': true,
      'agentLaunch': true,
    },
  };
  return {
    ...info,
    'capabilities': {...(info['capabilities']! as Map), ...capabilities},
  };
}

/// 假的後端：照路徑回固定的資料，記下收到的請求。
class FakeApi extends Api {
  FakeApi() : super('http://fake');

  final requests = <(String, String, Object?)>[];

  /// 「服务器」清單。
  var servers = <Map<String, Object?>>[
    {
      'id': 'r1',
      'name': 'nas-01',
      'url': 'https://nas-01.example.com/',
      'state': 'online',
      'os': 'linux',
      'arch': 'x86_64',
      'version': '0.2.1',
      'waiting': 2,
      'createdAt': DateTime(2026, 11, 3, 10).millisecondsSinceEpoch,
    },
  ];

  /// 別的測試檔另外給的回應（設定 → Agent 的各頁）：傳回 null 的照下面固定的資料。
  Object? Function(String method, String path, Object? body)? extra;

  Object? _answer(String method, String path, Object? body) {
    final own = extra?.call(method, path, body);
    if (own != null) return own;
    switch ((method, path)) {
      case ('GET', '/info'):
        return fakeInfo();
      case ('GET', '/servers'):
        return servers;
      case ('PATCH', '/servers/r1'):
        servers = [
          {...servers.first, ...(body! as Map).cast<String, Object?>()},
        ];
        return servers.first;
      case ('PUT', '/servers/r1/connection'):
        servers = [
          {...servers.first, 'state': (body! as Map)['connected'] == true ? 'online' : 'disconnected'},
        ];
        return servers.first;
      case ('GET', '/devices'):
        return [
          {
            'id': 'd1',
            'tokenId': 't1',
            'tokenLabel': '默认',
            'name': 'iPhone · Tap-Code 应用',
            'agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15',
            'createdAt': DateTime(2026, 11, 1, 9).millisecondsSinceEpoch,
            'seenAt': _now,
            'current': true,
          },
          {
            'id': 'd2',
            'tokenId': 't1',
            'tokenLabel': '默认',
            'name': 'Mac · Chrome',
            'agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0 Safari/537.36',
            'createdAt': DateTime(2026, 10, 20, 9).millisecondsSinceEpoch,
            'seenAt': _now - 3 * 3600000,
            'current': false,
          },
        ];
      case ('GET', '/tokens'):
        return [
          {
            'id': 't1',
            'label': '默认',
            'createdAt': null,
            'usedAt': null,
            'devices': 2,
            'current': true,
            'viewable': false,
          },
        ];
      case ('GET', '/system/update'):
        return {
          'available': true,
          'channel': 'preview',
          'installed': {
            'version': '0.3.0-preview.12',
            'channel': 'preview',
            'web': '421',
            'server': '198',
            'parsers': [
              {'id': 'claude', 'version': 4},
              {'id': 'codex', 'version': 4},
            ],
            'deployedAt': DateTime(2026, 11, 10, 9, 5).millisecondsSinceEpoch,
          },
          'check': {'checkedAt': _now - 5 * 60000},
          'latest': {
            'version': '0.3.0-preview.13',
            'channel': 'preview',
            'notes': '- 设置可以在应用里打开\n- 修复日志的筛选',
            'web': '423',
            'server': '198',
            'webChanged': true,
            'serverChanged': false,
            'parsers': [
              {'id': 'claude', 'version': 4},
              {'id': 'codex', 'version': 4},
            ],
            'size': 9437184,
            'newer': true,
            'restart': false,
          },
          'download': {'state': 'idle'},
        };
      case ('GET', '/prices'):
        return {'synced': false, 'builtinDate': '2026-11-10', 'source': 'raw.githubusercontent.com'};
      case ('GET', '/parsers'):
        return [
          {'agent': 'claude', 'version': 4, 'at': _now, 'unknown': []},
          {'agent': 'codex', 'version': 4, 'at': _now, 'unknown': []},
        ];
      case ('GET', '/themes'):
        return {'themes': []};
      case ('GET', '/plugins'):
        return defaultPluginList();
      case ('GET', '/plugins/lang-convert/settings'):
        return {'settings': null};
      case ('GET', '/metrics'):
        return {'since': _now - 3600000, 'process': [], 'scans': []};
      case ('PUT', '/system/identity'):
        return {'name': (body! as Map)['name'], 'icon': null};
    }
    if (path.startsWith('/logs')) {
      return {
        'entries': [
          {'seq': 1, 'at': _now - 60000, 'level': 'info', 'source': 'server', 'message': '会话已开始：修好登录（claude）'},
          {
            'seq': 2,
            'at': _now - 30000,
            'level': 'warn',
            'source': 'page',
            'device': 'iPhone · Safari',
            'message': '工作区连线中断',
          },
          {'seq': 3, 'at': _now - 1000, 'level': 'error', 'source': 'server', 'message': '推送到 web.push.apple.com 失败'},
        ],
      };
    }
    if (path.endsWith('/status')) {
      return {
        'available': true,
        'updatable': true,
        'version': '2.1.321',
        'auth': {'ok': true, 'text': '已登录'},
      };
    }
    if (path.endsWith('/release')) return {'latest': '2.1.322', 'newer': false};
    throw ApiError('没有这个接口：$method $path', 404);
  }

  Future<T> _call<T>(String method, String path, Object? body) async {
    requests.add((method, path, body));
    var answer = _answer(method, path, body);
    // 別的測試檔可以晚一點才回（[extra] 傳回 Future，例如並行的讀取與保存）。
    if (answer is Future<Object?>) answer = await answer;
    // 照真的後端一樣經過 JSON，型別才會是 Map<String, dynamic>。
    return jsonDecode(jsonEncode(answer)) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _call<T>('POST', path, body ?? const {});

  @override
  Future<T> put<T>(String path, [Object? body]) => _call<T>('PUT', path, body ?? const {});

  @override
  Future<T> patch<T>(String path, [Object? body]) => _call<T>('PATCH', path, body ?? const {});

  @override
  Future<T> patchWithin<T>(String path, Object? body, Duration wait) => _call<T>('PATCH', path, body ?? const {});

  @override
  Future<T> delete<T>(String path) => _call<T>('DELETE', path, null);
}

class FakeSpace extends ServerSpace {
  FakeSpace(this.fake) : super(const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

class _RelaySpace extends ServerSpace {
  _RelaySpace(this.fake)
    : super(
        const Server(id: 'r1', name: 'nas-01', address: 'http://fake', token: 't'),
        relay: 'r1',
      );

  final FakeApi fake;

  @override
  Api get api => fake;
}

/// 不連後端的工作區：本機一台，連上的其他伺服器一台（nas-01）。
class FakeWorkspace extends Workspace {
  FakeWorkspace(super.servers);

  final api = FakeApi();
  final relayApi = FakeApi();
  late final space = FakeSpace(api);
  late final remote = _RelaySpace(relayApi)..remote = RemoteServer.fromJson(api.servers.first.cast<String, dynamic>());
  bool relayRemoved = false;

  void relayLinkChanged(Link link, String reason) {
    remote
      ..link = link
      ..linkReason = reason;
    notifyListeners();
  }

  void relayChanged({String? state, String? error}) {
    relayRemoved = state == null;
    if (state != null) {
      remote.remote = RemoteServer.fromJson({...api.servers.first, 'state': state, 'error': error});
    }
    notifyListeners();
  }

  @override
  List<ServerSpace> get spaces => [space];

  @override
  List<ServerSpace> get relays => [if (!relayRemoved) remote];

  @override
  List<Session> get sessions => const [];

  @override
  Future<void> reloadServers() async {}
}

class _Opener extends StatefulWidget {
  const _Opener({required this.open});

  final Future<void> Function(BuildContext context) open;

  @override
  State<_Opener> createState() => _OpenerState();
}

class _OpenerState extends State<_Opener> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.open(context));
  }

  @override
  Widget build(BuildContext context) => ColoredBox(color: TapTheme.colorsOf(context).sessionBg);
}

/// 打開設定（手機或電腦），傳回偏好與工作區。
Future<({Prefs prefs, FakeWorkspace workspace})> open(
  WidgetTester tester, {
  Brightness brightness = Brightness.light,
  bool desktop = false,
  bool themeOverlay = false,
  bool? allowDirectConnect,
  SectionId? section,
  String? targetId,
  Object? Function(String method, String path, Object? body)? extra,
  // 打開設定之前先做的事（例如會話欄已經讀到更新摘要）。
  Future<void> Function(FakeWorkspace workspace)? prepare,
  // 包在整個 App 外面的一層（主題的截圖照 main.dart 包 TapFontScope 換主題自帶的字體）。
  Widget Function(Widget app)? around,
}) async {
  // 工作區不連後端（記住的伺服器是空的，本機是假的那一台）；設定的「记住此设备」「退出登录」照另一份記住的伺服器。
  final servers = Servers(
    MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
  );
  await servers.load();
  final workspace = FakeWorkspace(Servers(MemoryStore()));
  // 打開設定之前就換上（第一層的摘要一打開就讀插件的設定）。
  workspace.api.extra = extra;
  await prepare?.call(workspace);
  final prefs = Prefs.memory();
  Widget opener(BuildContext context) => _Opener(
    open: (context) => showSettings(
      context,
      workspace: workspace,
      prefs: prefs,
      servers: servers,
      section: section,
      targetId: targetId,
      allowDirectConnect: allowDirectConnect,
    ),
  );
  final Widget app;
  if (desktop) {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    app = MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: false,
        child: TapThemeScope(brightness: brightness, child: child!),
      ),
      home: Builder(builder: opener),
    );
  } else {
    await phone(tester);
    app = themeOverlay
        ? MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(fontFamily: testSans, brightness: brightness),
            builder: (context, child) => TapThemeScope(brightness: brightness, child: child!),
            home: Builder(builder: opener),
          )
        : wrap(Builder(builder: opener), brightness);
  }
  await tester.pumpWidget(around == null ? app : around(app));
  await tester.pumpAndSettle();
  return (prefs: prefs, workspace: workspace);
}

/// 「版本与更新」切到「执行内核」標籤頁。
Future<void> openCoreTab(WidgetTester tester) async {
  final tab = find.byKey(const ValueKey('update-tab:core'));
  await tester.ensureVisible(tab);
  await tester.pumpAndSettle();
  await tester.tap(tab);
  await tester.pumpAndSettle();
}

Future<void> tapText(WidgetTester tester, String text) async {
  await tester.ensureVisible(find.text(text).last);
  await tester.pumpAndSettle();
  await tester.tap(find.text(text).last);
  await tester.pumpAndSettle();
}

void main() {
  for (final method in ['返回鍵', '右滑', '雙指右滑', '滑過整頁寬度', '關閉分類']) {
    testWidgets('工作區從抽屜開啟設定、以$method返回後可以再次開啟', (tester) async {
      await phone(tester);
      final servers = Servers(MemoryStore());
      final workspace = FakeWorkspace(servers);
      final prefs = Prefs.memory();
      await tester.pumpWidget(wrap(WorkspacePage(workspace: workspace, prefs: prefs), Brightness.light));
      await tester.pumpAndSettle();
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      for (var attempt = 0; attempt < 3; attempt++) {
        await tester.tap(find.bySemanticsLabel('查看会话'));
        await tester.pumpAndSettle();
        await tester.tap(find.bySemanticsLabel('设置'));
        await tester.pumpAndSettle();
        expect(find.text('设置'), findsOneWidget);
        if (method == '返回鍵') {
          await tester.tap(find.bySemanticsLabel('返回'));
        } else if (method == '關閉分類') {
          await tapText(tester, '外观');
          await tester.tap(find.bySemanticsLabel('关闭'));
        } else {
          final first = await tester.startGesture(const Offset(20, 350), pointer: 1);
          await first.moveBy(Offset(method == '滑過整頁寬度' ? 410 : 260, 0), timeStamp: const Duration(milliseconds: 600));
          if (method == '雙指右滑') {
            final second = await tester.startGesture(const Offset(300, 600), pointer: 2);
            await second.up();
          }
          await first.up(timeStamp: const Duration(milliseconds: 700));
        }
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 400));
        expect(navigator.canPop(), isFalse);
        expect(navigator.userGestureInProgress, isFalse);
        expect(find.text('设置'), findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
      workspace.dispose();
      workspace.space.dispose();
      workspace.remote.dispose();
      servers.dispose();
      prefs.dispose();
    });
  }

  for (final brightness in Brightness.values) {
    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('手機的第一層：分組的分類，每列寫目前的值（${brightness.name}）', (tester) async {
        await open(tester, brightness: brightness);
        expect(find.text('设置'), findsOneWidget);
        expect(find.text('本设备'), findsOneWidget);
        expect(find.text('当前设备的显示、通知与版本更新'), findsOneWidget);
        expect(find.text('Agent 与对话'), findsOneWidget);
        expect(find.text('影响此服务器上的所有设备与会话'), findsOneWidget);
        // 摘要：外观寫主題與字號，Agent 寫已偵測的 CLI。
        expect(find.bySemanticsLabel(RegExp(r'^外观，Claude · 跟随系统，界面 13，对话 14，终端 12')), findsOneWidget);
        await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/settings_${brightness.name}.png'));
      });
    }

    testWidgets('外观：更改即时自动保存，不显示底部保存列（${brightness.name}）', (tester) async {
      final opened = await open(tester, brightness: brightness);
      await tapText(tester, '外观');
      expect(find.bySemanticsLabel('返回设置'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('放大界面'));
      await tester.pumpAndSettle();
      // 外观偏好即时自动保存，不再出现底部保存列。
      expect(opened.prefs.uiSize(touch: true), 14);
      expect(find.text('保存'), findsNothing);
      await expectLater(
        find.byType(Navigator),
        matchesGoldenFile('goldens/settings_appearance_${brightness.name}.png'),
      );
    });
  }

  testWidgets('对话解析：手機上從這一類打開某個 CLI 的那一頁可以捲動，內容比畫面長時不溢出', (tester) async {
    // 確保 Codex 有未識別紀錄且內容超過畫面高度時整頁可捲動，不致下方溢出看不到。
    final kinds = [
      for (var i = 0; i < 12; i++)
        {
          'name': 'unknown_kind_$i',
          'lines': 54,
          'state': 'unknown',
          'versions': ['0.166.0'],
          'sample': {'type': 'unknown_kind_$i'},
        },
    ];
    await open(
      tester,
      extra: (method, path, body) => switch ((method, path)) {
        ('GET', '/agents/codex/parser') => {
          'version': 5,
          'builtin': '0.166.0',
          'checked': '0.166.0',
          'source': 'server/src/harness/codex',
          'verified': null,
          'changes': [
            {'version': 5, 'text': '工作中插入的消息附带的图片显示为缩略图'},
          ],
          'records': {
            'bytes': 38445488,
            'files': 11,
            'newest': _now - 3600000,
            'roots': ['/root/.codex/sessions', '/root/.codex/archived_sessions'],
          },
          'census': {
            'at': _now - 600000,
            'files': 11,
            'lines': 9728,
            'bytes': 38445488,
            'broken': 0,
            'left': 0,
            'partial': 0,
            'versions': [
              {'version': '0.166.0', 'files': 11, 'lines': 9728},
            ],
            'kinds': kinds,
          },
        },
        _ => null,
      },
    );
    await tapText(tester, '对话解析');
    await tester.tap(find.bySemanticsLabel(RegExp(r'^Codex')).last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // 最後一筆未識別的紀錄捲得到。
    await tester.ensureVisible(find.textContaining('unknown_kind_11').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getRect(find.textContaining('unknown_kind_11').last).bottom, lessThanOrEqualTo(874));
  });

  testWidgets('外观的字體：每一種用自己的字形寫名稱與樣字，說明照網頁端；選了即時生效', (tester) async {
    final opened = await open(tester);
    await tapText(tester, '外观');
    await tester.tap(find.text('字体').first);
    await tester.pumpAndSettle();
    final sheet = find.byType(SingleChildScrollView).last;
    TextStyle? styleOf(String text) =>
        tester.widget<Text>(find.descendant(of: sheet, matching: find.text(text)).first).style;
    expect(styleOf('Geist')!.fontFamily, 'Geist');
    expect(styleOf('IBM Plex Sans')!.fontFamily, 'IBMPlexSans');
    expect(styleOf('JetBrains Mono')!.fontFamily, 'JetBrainsMono');
    expect(find.descendant(of: sheet, matching: find.text('利落的几何感')), findsOneWidget);
    // 測試跑在用不到系統字型的平台：寫明以哪一種顯示。
    expect(find.descendant(of: sheet, matching: find.text('此平台无法使用系统字体，以 Inter 显示')), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.text('宋体')), findsNothing);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/settings_font_ui_light.png'));
    await tester.tap(find.bySemanticsLabel('Geist'));
    await tester.pumpAndSettle();
    expect(opened.prefs.uiFont, 'geist');
    // 收起字體頁回到外观，不顯示底部保存列。
    Navigator.of(tester.element(sheet)).pop();
    await tester.pumpAndSettle();
    expect(find.text('保存'), findsNothing);
    expect(opened.prefs.uiFont, 'geist');
  });

  testWidgets('外观的等宽字体：只列等寬字體，手機預設 Inconsolata（dark）', (tester) async {
    await open(tester, brightness: Brightness.dark);
    await tapText(tester, '外观');
    await tapText(tester, '等宽字体');
    final sheet = find.byType(SingleChildScrollView).last;
    expect(find.descendant(of: sheet, matching: find.text('Maple Mono')), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.text('Geist')), findsNothing);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/settings_font_mono_dark.png'));
  });

  testWidgets('外观的对话字体：多「跟随界面」與宋體（思源宋體）', (tester) async {
    await open(tester);
    await tapText(tester, '外观');
    // 「界面」段多了字重一列，「对话」段的字体可能已在畫面外：先捲到它再點。
    await tester.ensureVisible(find.text('字体').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('字体').last);
    await tester.pumpAndSettle();
    final sheet = find.byType(SingleChildScrollView).last;
    expect(find.descendant(of: sheet, matching: find.text('跟随界面')), findsOneWidget);
    final serif = tester.widget<Text>(find.descendant(of: sheet, matching: find.text('宋体')));
    expect(serif.style!.fontFamily, 'NotoSerifSC');
    expect(find.descendant(of: sheet, matching: find.text('适合读长文')), findsOneWidget);
  });

  testWidgets('输入：更改即时自动保存，关闭设置不再弹出未保存确认', (tester) async {
    final opened = await open(tester);
    await tapText(tester, '输入');
    await tester.tap(find.bySemanticsLabel('回车直接发送'));
    await tester.pumpAndSettle();
    expect(opened.prefs.enterSends(touch: true), isTrue);
    await tester.tap(find.bySemanticsLabel('关闭'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.text('设置'), findsNothing);
  });

  testWidgets('服务器与连接：当前连接与中转服务器各一列，点进去断开连接送到主机后端', (tester) async {
    final opened = await open(tester);
    await tapText(tester, '服务器与连接');
    expect(find.text('当前连接'), findsOneWidget);
    expect(find.text('中转'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'^nas-01，Linux · x86_64，Tap-Code 0.2.1，2 个在等你')), findsOneWidget);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/settings_servers_light.png'));
    await tester.tap(find.bySemanticsLabel(RegExp(r'^nas-01，')));
    await tester.pumpAndSettle();
    expect(find.text('https://nas-01.example.com/'), findsOneWidget);
    expect(find.text('断开连接'), findsOneWidget);
    await tester.tap(find.text('断开连接'));
    await tester.pumpAndSettle();
    expect(
      opened.workspace.api.requests.any(
        (request) =>
            request.$1 == 'PUT' && request.$2 == '/servers/r1/connection' && (request.$3! as Map)['connected'] == false,
      ),
      isTrue,
    );
    expect(find.text('连接'), findsWidgets);
  });

  testWidgets('设备与访问令牌统一管理扫码授权、记住登录、退出与设备列表；输入页不再显示预览自动加载标注', (tester) async {
    await open(tester);
    await tapText(tester, '输入');
    expect(find.text('预览自动加载标注'), findsNothing);
    await tester.tap(find.bySemanticsLabel('返回设置'));
    await tester.pumpAndSettle();

    await tapText(tester, '设备与访问令牌');
    expect(find.text('扫码授权新设备'), findsOneWidget);
    expect(find.text('在此设备记住登录'), findsOneWidget);
    expect(find.text('退出登录'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'^iPhone · Tap-Code 应用（当前设备）')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'（本机）')), findsNothing);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/settings_device_light.png'));
  });

  testWidgets('设备与访问令牌：过滤配对衍生令牌，支持新建访问令牌与轮换重置（不暴露查看凭据）', (tester) async {
    final opened = await open(
      tester,
      extra: (method, path, body) => switch ((method, path)) {
        ('GET', '/tokens') => [
          {
            'id': 't1',
            'label': '默认',
            'createdAt': null,
            'usedAt': null,
            'devices': 2,
            'current': true,
            'viewable': true,
          },
          {
            'id': 'tp',
            'label': '配对内部条目',
            'createdAt': _now,
            'usedAt': _now,
            'devices': 1,
            'current': false,
            'pairing': true,
          },
        ],
        ('POST', '/tokens') => {'token': 'tap_demo_secret', 'expiresAt': null},
        ('POST', '/tokens/t1/rotate') => {'token': 'tap_rotated_secret', 'expiresAt': null},
        _ => null,
      },
    );
    await tapText(tester, '设备与访问令牌');
    expect(find.text('默认'), findsOneWidget);
    expect(find.text('当前设备所用'), findsOneWidget);
    expect(find.text('配对内部条目'), findsNothing);

    await tapText(tester, '新建访问令牌');
    expect(find.text('新建访问令牌'), findsWidgets);
    await tester.enterText(find.byType(EditableText).last, '办公室电脑');
    await tester.pump();
    await tapText(tester, '新建');
    await tester.pumpAndSettle();
    expect(find.text('访问令牌已新建'), findsOneWidget);
    expect(find.text('tap_demo_secret'), findsOneWidget);
    expect(find.text('复制令牌'), findsOneWidget);
    await tapText(tester, '完成');

    await tapText(tester, '默认');
    expect(find.text('查看凭据'), findsNothing);
    expect(find.text('轮换重置'), findsOneWidget);
    await tapText(tester, '轮换重置');
    expect(find.textContaining('重新生成后旧令牌立即失效'), findsOneWidget);
    await tapText(tester, '确认轮换');
    expect(opened.workspace.api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/tokens/t1/rotate'), isTrue);
    expect(find.text('tap_rotated_secret'), findsOneWidget);
    expect(find.text('复制令牌'), findsOneWidget);
  });

  testWidgets('局域网访问与扫码生成器：仅监听 127.0.0.1 时拦截无效二维码并引导开启；开启后支持局域网与 Tailscale 切换', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    var listenAddr = '127.0.0.1:3001';
    const localServer = Server(id: 'b1', name: '本机', address: 'http://127.0.0.1:3001', token: 't', device: 'd1');
    final servers = Servers(MemoryStore([localServer]));
    await servers.load();
    final api = FakeApi();
    api.extra = (method, path, _) => switch ((method, path)) {
      ('GET', '/info') => {
        ...fakeInfo(),
        'listenAddress': listenAddr,
        'lanAddresses': ['192.168.1.20', '100.88.1.5'],
      },
      ('POST', '/pairings') => {
        'id': 'p1',
        'code': '0123456789abcdef0123456789abcdef',
        'short': 'ABCD2345',
        'expiresAt': DateTime.now().millisecondsSinceEpoch + 300000,
      },
      ('DELETE', '/pairings/p1') => <String, Object?>{},
      _ => null,
    };
    final loopbackSpace = _LoopbackFakeSpace(api, localServer);
    final workspace = _CustomRootWorkspace(Servers(MemoryStore()), loopbackSpace);
    final prefs = Prefs.memory();
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        _Opener(
          open: (context) =>
              showSettings(context, workspace: workspace, prefs: prefs, servers: servers, section: SectionId.device),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    // 1. 僅監聽 127.0.0.1 時，不生成無效二維碼，直接顯示提醒與一鍵跳轉按鈕。
    expect(find.text('当前主机仅监听 127.0.0.1，其他设备无法直接扫码连接'), findsOneWidget);
    expect(find.text('生成二维码'), findsNothing);
    await tapText(tester, '前往开启局域网访问');
    expect(find.text('当前监听状态'), findsOneWidget);
    expect(find.text('TAP_CODE_LISTEN=0.0.0.0:3001'), findsOneWidget);
    expect(find.text('tailscale serve --bg http://127.0.0.1:3001'), findsOneWidget);

    // 2. 當伺服器監聽 0.0.0.0:3001 時，「局域网访问」自動顯示一鍵掃碼接入卡並區分局域網與 Tailscale 膠囊。
    listenAddr = '0.0.0.0:3001';
    final controller = SettingsScope.read(tester.element(find.byType(SectionPane)));
    await controller.loadInfo();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('手机与其他设备一键扫码接入'), findsOneWidget);
    expect(find.text('ABCD-2345'), findsOneWidget);
    expect(find.text('局域网 192.168.1.20'), findsWidgets);
    expect(find.text('Tailscale 100.88.1.5'), findsWidgets);
    expect(find.text('http://192.168.1.20:3001'), findsOneWidget);

    await tapText(tester, 'Tailscale 100.88.1.5');
    expect(find.text('http://100.88.1.5:3001'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    workspace.dispose();
    loopbackSpace.dispose();
    servers.dispose();
    prefs.dispose();
  });

  testWidgets('版本与更新：版本更新、更新日志、频道与执行内核详情', (tester) async {
    await open(tester);
    await tapText(tester, '版本与更新');
    await openCoreTab(tester);
    expect(find.text('新版本 0.3.0-preview.13'), findsOneWidget);
    expect(find.text('v423'), findsOneWidget);
    expect(find.text('下载更新'), findsOneWidget);
    expect(find.text('更新日志'), findsOneWidget);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/settings_update_light.png'));
  });

  testWidgets('软件更新：已是最新版本时仍展示完整更新日志与当前版本标记', (tester) async {
    const notes = '''
## 0.3.0-preview.15 · 12月1日
- 独立软件更新中心与更新日志
## 0.3.0-preview.14 · 11月30日
- 优化设置页分类
## 0.3.0-preview.13 · 11月29日
- 修复终端重复行
## 0.3.0-preview.12 · 11月28日
- 早期历史改动
''';
    await open(
      tester,
      desktop: true,
      extra: (method, path, _) => switch ((method, path)) {
        ('GET', '/system/update') => {
          'available': true,
          'channel': 'preview',
          'installed': {'version': '0.3.0-preview.15', 'channel': 'preview', 'web': '437', 'server': '253'},
          'check': {'checkedAt': _now - 60000},
          'latest': {
            'version': '0.3.0-preview.15',
            'channel': 'preview',
            'notes': '',
            'releaseNotes': notes,
            'newer': false,
          },
          'download': {'state': 'idle'},
        },
        _ => null,
      },
    );
    await tapText(tester, '版本与更新');
    await openCoreTab(tester);
    expect(find.text('已是最新版本（预览版最新是 0.3.0-preview.15）'), findsOneWidget);
    expect(find.text('更新日志'), findsOneWidget);
    expect(find.text('当前版本'), findsOneWidget);
    expect(find.text('独立软件更新中心与更新日志'), findsOneWidget);
    expect(find.text('优化设置页分类'), findsNothing);
    expect(find.text('早期历史改动'), findsNothing);
    await tapText(tester, '展开其余 3 个历史版本');
    expect(find.text('优化设置页分类'), findsOneWidget);
    expect(find.text('早期历史改动'), findsOneWidget);
  });

  // 更新記錄分為獨立的英文（### Changelog）與簡體中文（### 更新日志）段落（舊版交錯縮排格式亦向下相容），
  // 頁面提供「中文／English」語言切換，不再中英混排於同一條目。
  for (final desktop in [false, true]) {
    for (final tone in Brightness.values) {
      testWidgets('软件更新：更新日志支持中文与英文独立切换（${desktop ? '桌面' : '手机'}，${tone.name}）', (tester) async {
        const notes = '''
### Changelog

## pre-0.0.5 · Dec 19
- Release notes are now separated into English and Simplified Chinese
- The macOS client icon is rounder and more polished
## pre-0.0.4 · Dec 18
- General improvements and fixes.

### 更新日志

## pre-0.0.5 · 12月19日
- 更新日志改为独立的简体中文与英文段落
- macOS 客户端图标更圆润、更有质感
## pre-0.0.4 · 12月18日
- 常规改进与修复。
## pre-0.0.3 · 12月17日
- 早期的单语记录
''';
        await open(
          tester,
          desktop: desktop,
          brightness: tone,
          extra: (method, path, _) => switch ((method, path)) {
            ('GET', '/system/update') => {
              'available': true,
              'channel': 'preview',
              'installed': {'version': 'pre-0.0.4', 'channel': 'preview', 'web': '437', 'server': '253'},
              'check': {'checkedAt': _now - 60000},
              'latest': {
                'version': 'pre-0.0.5',
                'channel': 'preview',
                'releaseNotes': notes,
                'web': '439',
                'server': '253',
                'webChanged': true,
                'serverChanged': false,
                'size': 9437184,
                'newer': true,
                'restart': false,
              },
              'download': {'state': 'idle'},
            },
            _ => null,
          },
        );
        await tapText(tester, '版本与更新');
        await openCoreTab(tester);
        final zhItem = find.text('更新日志改为独立的简体中文与英文段落');
        expect(zhItem, findsOneWidget);
        expect(find.text('Release notes are now separated into English and Simplified Chinese'), findsNothing);
        await tapText(tester, '展开其余 2 个历史版本');
        expect(find.text('常规改进与修复。'), findsOneWidget);
        expect(find.text('早期的单语记录'), findsOneWidget);

        await tapText(tester, 'English');
        expect(find.text('Release notes are now separated into English and Simplified Chinese'), findsOneWidget);
        expect(find.text('General improvements and fixes.'), findsOneWidget);
        expect(find.text('更新日志改为独立的简体中文与英文段落'), findsNothing);

        await tapText(tester, '中文');
        expect(zhItem, findsOneWidget);
        if (Platform.environment['TAP_COMPONENT_SHOTS'] case final dir?) {
          await tester.ensureVisible(zhItem);
          await tester.pumpAndSettle();
          await expectLater(
            find.byType(Navigator),
            matchesGoldenFile('$dir/release-notes-bilingual-${desktop ? 'desktop' : 'phone'}-${tone.name}.png'),
          );
        }
      });
    }
  }

  // 還由旧版托管应用代管的部署（後端的 migrate），更新前部署腳本先遷移到系統服務、移除舊 App。只換前端的更新也
  // 寫要重啟，卡片裡一直寫著遷移的說明，確認時再寫一次。截圖照 TAP_COMPONENT_SHOTS 存到那個資料夾（不進倉庫）。
  for (final desktop in [false, true]) {
    for (final tone in Brightness.values) {
      testWidgets('执行内核：仍由旧版托管应用管理时写明先迁移（${desktop ? '桌面' : '手机'}，${tone.name}）', (tester) async {
        var ready = false;
        Map<String, Object?> status() => {
          'available': true,
          'migrate': true,
          'channel': 'preview',
          'installed': {
            'version': '0.3.0-preview.12',
            'channel': 'preview',
            'web': '421',
            'server': '198',
            'app': {'version': '30', 'tree': 'app1'},
            'deployedAt': DateTime(2026, 11, 10, 9, 5).millisecondsSinceEpoch,
          },
          'check': {'checkedAt': _now - 5 * 60000},
          'latest': {
            'version': '0.3.0-preview.13',
            'channel': 'preview',
            'notes': '- 设置可以在应用里打开',
            'web': '423',
            'server': '198',
            'webChanged': true,
            'serverChanged': false,
            'app': '30',
            'appChanged': false,
            'size': 9437184,
            'newer': true,
            'restart': true,
          },
          'download': ready ? {'state': 'ready', 'version': '0.3.0-preview.13', 'restart': true} : {'state': 'idle'},
        };
        final opened = await open(
          tester,
          desktop: desktop,
          brightness: tone,
          extra: (method, path, _) => switch ((method, path)) {
            ('GET', '/system/update') => status(),
            ('POST', '/system/update/download') => (ready = true, status()).$2,
            ('GET', '/sessions') => [],
            _ => null,
          },
        );
        Future<void> capture(String page) async {
          if (Platform.environment['TAP_COMPONENT_SHOTS'] case final dir?) {
            await expectLater(
              find.byType(Navigator),
              matchesGoldenFile('$dir/$page-${desktop ? 'desktop' : 'phone'}-${tone.name}.png'),
            );
          }
        }

        await tapText(tester, '版本与更新');
        await openCoreTab(tester);
        expect(find.text(migrateNote), findsOneWidget);
        expect(find.text('需先迁移到系统服务，应用时将重启内核'), findsOneWidget);
        expect(find.textContaining('不重启'), findsNothing);
        // 旧版托管应用移至废纸篓：對照表的最新版本寫「已移除」。
        expect(find.text('已移除'), findsOneWidget);
        await capture('kernel-migrate');
        await tapText(tester, '下载更新');
        expect(find.text('重新启动以应用'), findsOneWidget);
        await tapText(tester, '重新启动以应用');
        expect(find.text('确定重启'), findsOneWidget);
        expect(find.text('$migrateImpact执行内核将重启；现在没有正在执行的会话。'), findsOneWidget);
        expect(find.textContaining('旧版托管应用随之更换'), findsNothing);
        await capture('kernel-migrate-confirm');
        expect(opened.workspace.api.requests.where((request) => request.$2 == '/system/update/apply'), isEmpty);
      });
    }
  }

  testWidgets('從直連伺服器清單進入服務詳情，執行中的後端與部署版本分開顯示，只手動檢查更新', (tester) async {
    final status = {
      'available': true,
      'channel': 'preview',
      'canRestart': false,
      'installed': {'version': '0.5.1', 'channel': 'stable', 'server': '201', 'web': '501'},
      'running': {'server': '200'},
      'download': {'state': 'idle'},
    };
    final opened = await open(
      tester,
      extra: (method, path, _) => switch ((method, path)) {
        ('GET', '/system/update') => status,
        ('POST', '/system/update/check') => {
          ...status,
          'latest': {'version': '0.5.2', 'newer': true},
        },
        _ => null,
      },
    );
    await tapText(tester, '服务器与连接');
    await tapText(tester, '前往更新与维护执行内核');
    expect(find.text('0.5.1 · 正式版'), findsOneWidget);
    expect(find.text('v200'), findsOneWidget);
    expect(find.text('v501'), findsNothing);
    expect(find.text('v201'), findsNothing);
    expect(find.text('主机'), findsOneWidget);
    expect(find.text('系统'), findsOneWidget);
    expect(find.text('重启执行内核'), findsNothing);
    expect(opened.workspace.api.requests.any((request) => request.$2 == '/system/update/check'), isFalse);
    await tapText(tester, '检查更新');
    expect(opened.workspace.api.requests.where((request) => request.$2 == '/system/update/check'), hasLength(1));
    expect(opened.workspace.api.requests.any((request) => request.$2 == '/system/service/restart'), isFalse);
    // 帶著設定項跳過來會高亮 1.5 秒：讓計時走完。
    await tester.pump(const Duration(milliseconds: 1600));
  });

  testWidgets('讀取服務詳情失敗後仍可重新讀取，未開啟更新功能時顯示原因', (tester) async {
    var attempts = 0;
    await open(
      tester,
      extra: (method, path, _) {
        if (method != 'GET' || path != '/system/update') return null;
        if (++attempts == 1) throw const ApiError.unreachable();
        return {
          'available': false,
          'reason': '此部署未配置在线更新',
          'installed': {'server': '310'},
        };
      },
    );
    await tapText(tester, '版本与更新');
    await openCoreTab(tester);
    expect(find.text('读取内核信息失败：无法连接执行内核'), findsOneWidget);
    await tapText(tester, '重新读取');
    expect(find.text('v310'), findsOneWidget);
    expect(find.text('此部署未配置在线更新'), findsOneWidget);
    expect(attempts, 2);
  });

  testWidgets('伺服器允許重啟時經確認才送出，不必先下載更新', (tester) async {
    Map<String, Object?> status({bool restarting = false}) => {
      'available': true,
      'canRestart': true,
      'download': {'state': 'idle'},
      if (restarting) 'job': {'kind': 'restart', 'startedAt': 1, 'running': true},
    };
    final opened = await open(
      tester,
      extra: (method, path, _) => switch ((method, path)) {
        ('GET', '/system/update') => status(),
        ('POST', '/system/service/restart') => status(restarting: true),
        ('GET', '/sessions') => [],
        _ => null,
      },
    );
    await tapText(tester, '版本与更新');
    await openCoreTab(tester);
    await tapText(tester, '重启');
    bool requested() => opened.workspace.api.requests.any((request) => request.$2 == '/system/service/restart');
    expect(requested(), isFalse);
    await tester.pump(const Duration(milliseconds: 650));
    await tapText(tester, '确定重启');
    expect(requested(), isTrue);
  });

  for (final desktop in [false, true]) {
    for (final tone in Brightness.values) {
      testWidgets('统一「版本与更新」页：先显示客户端标签页，执行内核在另一个标签页（${desktop ? '桌面' : '手机'}，${tone.name}）', (tester) async {
        DirectClientUpdater.debugReset();
        debugDefaultTargetPlatformOverride = desktop ? TargetPlatform.macOS : TargetPlatform.iOS;
        final previousLauncher = urlLauncher;
        final urls = <Uri>[];
        urlLauncher = (uri) async {
          urls.add(uri);
          return true;
        };
        addTearDown(() {
          DirectClientUpdater.debugReset();
          urlLauncher = previousLauncher;
          debugDefaultTargetPlatformOverride = null;
        });
        final target = await open(tester, desktop: desktop, brightness: tone);
        await tapText(tester, '版本与更新');
        expect(find.text('客户端更新'), findsOneWidget);
        expect(find.byKey(const ValueKey('update-tab:core')), findsOneWidget);
        expect(find.textContaining('影响此服务器的所有设备与会话'), findsNothing);
        await tapText(tester, '前往发布页面');
        expect(urls.single.toString(), 'https://github.com/tapaixx/Tap-Code/releases');
        expect(target.workspace.api.requests.where((r) => r.$2.startsWith('/system/update') && r.$1 != 'GET'), isEmpty);
        expect(find.text('重启执行内核'), findsNothing);
        const ownVersion = String.fromEnvironment('TAP_CODE_CLIENT_VERSION');
        const ownBuild = String.fromEnvironment('TAP_CODE_CLIENT_BUILD');
        expect(find.text(ownVersion.isEmpty ? '开发构建' : ownVersion), findsWidgets);
        if (ownBuild.isNotEmpty) expect(find.text(ownBuild), findsNothing);
        if (Platform.environment['TAP_COMPONENT_SHOTS'] case final dir?) {
          await expectLater(
            find.byType(Navigator),
            matchesGoldenFile('$dir/unified-update-${desktop ? 'desktop' : 'phone'}-${tone.name}.png'),
          );
        }
      });
    }
  }

  // Mac 版的取得方式跟 iPhone 版不同（臨時簽名的 DMG，不必自己簽名）。
  testWidgets('客户端：Mac 版写 Mac 的 DMG，iPhone 版写 IPA', (tester) async {
    DirectClientUpdater.debugReset();
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      await open(tester);
      await tapText(tester, '版本与更新');
      expect(find.textContaining('.dmg 安装包'), findsOneWidget);
      expect(find.text('检查客户端更新'), findsOneWidget);
      expect(find.text('前往发布页面'), findsOneWidget);
      const ownVersion = String.fromEnvironment('TAP_CODE_CLIENT_VERSION');
      expect(find.text(ownVersion.isEmpty ? '开发构建' : ownVersion), findsWidgets);
    } finally {
      DirectClientUpdater.debugReset();
      debugDefaultTargetPlatformOverride = null;
    }
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await open(tester);
      await tapText(tester, '版本与更新');
      expect(find.textContaining('.ipa 安装包'), findsOneWidget);
    } finally {
      DirectClientUpdater.debugReset();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  group('设置 → 版本与更新：执行内核纯内核更新（不含旧捆绑网页端信息）', () {
    testWidgets('执行内核卡片仅展示并下载 Tap Code Core，不再混杂旧版合并网页客户端文案', (tester) async {
      var downloaded = false;
      Map<String, Object?> status() => {
        'available': true,
        'channel': 'preview',
        'installed': {
          'version': 'pre-0.0.37',
          'channel': 'preview',
          'web': 'pre-0.1.3',
          'webVersion': 'pre-0.1.3',
          'server': '198',
        },
        'check': {'checkedAt': _now - 60000},
        'latest': {
          'version': 'pre-0.0.38',
          'channel': 'preview',
          'size': 9437184,
          'newer': true,
          'restart': true,
          'webClient': {'version': 'pre-0.1.4', 'minCore': 'pre-0.0.38', 'newer': true, 'blocked': false},
        },
        'download': downloaded ? {'state': 'ready', 'version': 'pre-0.0.38', 'restart': true} : {'state': 'idle'},
      };
      final opened = await open(
        tester,
        desktop: true,
        extra: (method, path, _) => switch ((method, path)) {
          ('GET', '/system/update') => status(),
          ('POST', '/system/update/download') => (downloaded = true, status()).$2,
          _ => null,
        },
      );
      await tapText(tester, '版本与更新');
      await openCoreTab(tester);
      expect(find.text('部署版本'), findsNothing);
      expect(find.text('预览版 pre-0.0.37'), findsOneWidget);
      expect(find.text('执行内核 预览版 pre-0.0.38'), findsOneWidget);
      expect(find.text('需要重启执行内核。'), findsOneWidget);
      expect(find.text('网页客户端 预览版 pre-0.1.4'), findsNothing);
      expect(find.text('下载更新'), findsOneWidget);
      await tapText(tester, '下载更新');
      expect(opened.workspace.api.requests.where((r) => r.$2 == '/system/update/download'), hasLength(1));
      expect(find.text('已下载 预览版 pre-0.0.38'), findsOneWidget);
      expect(find.text('重新启动以应用'), findsOneWidget);
    });

    testWidgets('执行内核 serverTree 没变时写「执行内核程序没有变化，不会重启执行内核。」', (tester) async {
      await open(
        tester,
        desktop: true,
        extra: (method, path, _) => switch ((method, path)) {
          ('GET', '/system/update') => {
            'available': true,
            'channel': 'stable',
            'installed': {'version': '0.1', 'channel': 'stable'},
            'check': {'checkedAt': _now - 60000},
            'latest': {'version': '0.2', 'channel': 'stable', 'size': 8388608, 'newer': true, 'restart': false},
            'download': {'state': 'idle'},
          },
          _ => null,
        },
      );
      await tapText(tester, '版本与更新');
      await openCoreTab(tester);
      expect(find.text('正式版 0.1'), findsOneWidget);
      expect(find.text('执行内核 正式版 0.2'), findsOneWidget);
      expect(find.text('执行内核程序没有变化，不会重启执行内核。'), findsOneWidget);
    });

    testWidgets('旧的组合布局：执行内核已是最新、只有网页版有新版时显示网页版的下载卡片，不写「已是最新版本」', (tester) async {
      await open(
        tester,
        desktop: true,
        extra: (method, path, _) => switch ((method, path)) {
          ('GET', '/system/update') => {
            'available': true,
            'channel': 'preview',
            'installed': {'version': 'pre-0.0.37', 'channel': 'preview'},
            'check': {'checkedAt': _now - 60000},
            'latest': {
              'version': 'pre-0.0.37',
              'channel': 'preview',
              'newer': false,
              'restart': false,
              'webClient': {'version': 'pre-0.1.4', 'minCore': 'pre-0.0.37', 'newer': true, 'blocked': false},
            },
            'download': {'state': 'idle'},
          },
          _ => null,
        },
      );
      await tapText(tester, '版本与更新');
      await openCoreTab(tester);
      // 會話欄照樣提示網頁版有新版本：點進來要看得到那一版與「下载更新」。
      expect(find.text('网页客户端 预览版 pre-0.1.4'), findsOneWidget);
      expect(find.text('执行内核没有变化，只更换网页客户端，不会重启执行内核。'), findsOneWidget);
      expect(find.text('下载更新'), findsOneWidget);
      expect(find.text('已是最新版本（预览版最新是 预览版 pre-0.0.37）'), findsNothing);
    });
  });

  testWidgets('日志：新的在前，筛选只看警告与错误', (tester) async {
    await open(tester);
    await tapText(tester, '日志');
    expect(find.text('推送到 web.push.apple.com 失败'), findsOneWidget);
    expect(find.text('会话已开始：修好登录（claude）'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('只看警告与错误'));
    await tester.pumpAndSettle();
    expect(find.text('会话已开始：修好登录（claude）'), findsNothing);
    // 每 3 秒拿一次新的：讓計時走完。
    await tester.pump(const Duration(seconds: 4));
  });

  // 電腦首頁分類欄：依「本设备」「Agent 与对话」「执行内核」「访问与连接」四組呈現可收合大區標頭、開頭範圍說明、小類列與右側頁頭麵包屑。
  testWidgets('电脑：四组分类标头可收合展开，切换中转时面包屑标明目标服务器名称', (tester) async {
    await open(tester, desktop: true);
    expect(find.text('本设备'), findsWidgets);
    expect(find.text('当前设备的显示、通知与版本更新'), findsWidgets);
    expect(find.text('Agent 与对话'), findsWidgets);
    expect(find.text('影响此服务器上的所有设备与会话'), findsWidgets);
    // 右側頁頭顯示所屬大區與當前頁說明。
    expect(find.text('主题、深浅、终端配色、字号、字体、字重与对话宽度'), findsOneWidget);

    final input = tester.getRect(find.bySemanticsLabel('输入').first);
    expect(input.height, moreOrLessEquals(34.25, epsilon: 0.2));

    // 收合「Agent 与对话」大區後，底下的「插件」收起；再點一次展開回來。
    const agentHeader = '分类：Agent 与对话，4项';
    expect(find.bySemanticsLabel('插件'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel(agentHeader));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('插件'), findsNothing);
    await tester.tap(find.bySemanticsLabel(agentHeader));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('插件').hitTestable(), findsOneWidget);

    // 經「服务器」切換到中轉 nas-01 並點開伺服器分類時，右側頁頭麵包屑標明「（nas-01）」。
    final picker = find.bySemanticsLabel('查看哪台服务器的设置');
    await tester.ensureVisible(picker);
    await tester.pumpAndSettle();
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('nas-01'));
    await tester.pumpAndSettle();
    await tapText(tester, 'Agent');
    expect(find.text('Agent 与对话（nas-01） · 影响此服务器上的所有设备与会话'), findsOneWidget);
  });

  for (final desktop in [false, true]) {
    testWidgets('搜索（${desktop ? '电脑' : '手机'}）：「设备」「服务器」不灌水，输入「价格」可打开用量统计的模型价格段', (tester) async {
      await open(
        tester,
        desktop: desktop,
        extra: (method, path, _) => path.startsWith('/usage')
            ? {
                'generatedAt': _now,
                'from': '2026-10-14',
                'to': '2026-11-12',
                'days': const [],
                'byModel': const [],
                'byProject': const [],
                'sessions': const [],
                'totals': {
                  'today': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': 0.0},
                  'week': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': 0.0},
                  'month': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': 0.0},
                },
                'costPartial': false,
              }
            : null,
      );
      expect(find.text('本设备'), findsWidgets);
      expect(find.text('当前设备的显示、通知与版本更新'), findsWidgets);

      // 搜尋「设备」只列出真正含「设备」的分類，不列出整區其他分類，亦不出現已移除的舊拆頁。
      await tester.enterText(find.byType(EditableText).first, '设备');
      await tester.pumpAndSettle();
      expect(find.text('设备与访问令牌'), findsOneWidget);
      expect(find.text('此设备登录'), findsNothing);
      expect(find.text('设备与登录'), findsNothing);
      expect(find.text('输入'), findsNothing);
      expect(find.text('日志'), findsNothing);

      // 搜尋「服务器」首位為「服务器与连接」頁，按 Enter 打開「服务器与连接」頁而非「主题商店」。
      await tester.enterText(find.byType(EditableText).first, '服务器');
      await tester.pumpAndSettle();
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(find.text('添加服务器'), findsOneWidget);
      if (!desktop) {
        await tester.tap(find.bySemanticsLabel('返回设置'));
        await tester.pumpAndSettle();
      }

      await tester.tap(find.bySemanticsLabel('清除搜索'));
      await tester.pumpAndSettle();

      // 輸入「价格」：在手機首頁與電腦左側欄同時列出「执行机器（模型价格与自动更新）」與「模型价格（用量统计）」，點擊「模型价格」打開用量統計。
      await tester.enterText(find.byType(EditableText).first, '价格');
      await tester.pumpAndSettle();
      expect(find.text('模型价格'), findsOneWidget);
      expect(find.text('执行机器'), findsOneWidget);
      expect(find.textContaining('模型价格与自动更新'), findsOneWidget);
      await tapText(tester, '模型价格');
      expect(find.text('用量统计'), findsAtLeastNWidgets(1));
      expect(find.text('当前价格表'), findsOneWidget);
      expect(find.text('内置价格（2026-11-10 核对）'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1600));
    });
  }

  testWidgets('旧项目 id 深层链接：remember 导向「此设备登录」，model-prices 导向用量页「模型价格」', (tester) async {
    final servers = Servers(
      MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
    );
    await servers.load();
    final workspace = FakeWorkspace(Servers(MemoryStore()));
    workspace.api.extra = (method, path, _) => path.startsWith('/usage')
        ? {
            'generatedAt': _now,
            'from': '2026-10-14',
            'to': '2026-11-12',
            'days': const [],
            'byModel': const [],
            'byProject': const [],
            'sessions': const [],
            'totals': {
              'today': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': 0.0},
              'week': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': 0.0},
              'month': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': 0.0},
            },
            'costPartial': false,
          }
        : null;
    final prefs = Prefs.memory();
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    late BuildContext rootContext;
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: Builder(
          builder: (context) {
            rootContext = context;
            return const SizedBox.expand();
          },
        ),
      ),
    );

    unawaited(showSettings(rootContext, workspace: workspace, prefs: prefs, servers: servers, targetId: 'remember'));
    await tester.pumpAndSettle();
    expect(find.text('设备与访问令牌'), findsWidgets);
    expect(find.text('在此设备记住登录'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('关闭'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 450));

    unawaited(
      showSettings(rootContext, workspace: workspace, prefs: prefs, servers: servers, targetId: 'model-prices'),
    );
    await tester.pumpAndSettle();
    expect(find.text('用量统计'), findsOneWidget);
    expect(find.text('模型价格'), findsOneWidget);
    expect(find.text('当前价格表'), findsOneWidget);
  });

  testWidgets('电脑：左边分类、右边那一类，搜索找到字体在外观', (tester) async {
    await open(tester, desktop: true);
    expect(find.text('搜索设置'), findsOneWidget);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/settings_desktop_light.png'));
    await tester.enterText(find.byType(EditableText).first, '字体');
    await tester.pumpAndSettle();
    expect(find.text('界面字体、对话字体、等宽字体'), findsOneWidget);
  });

  testWidgets('中轉設定使用 Ctrl+K 聚焦頁內搜尋，工作區不另開搜尋面板', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final servers = Servers(MemoryStore());
    final workspace = FakeWorkspace(servers);
    final prefs = Prefs.memory();
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: WorkspacePage(workspace: workspace, prefs: prefs),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('设置').first);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('查看哪台服务器的设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('nas-01').last);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    final search = find.ancestor(of: find.byType(EditableText), matching: find.byType(SettingsScope));
    expect(search, findsOneWidget);
    final editable = find.descendant(of: search, matching: find.byType(EditableText)).first;
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
    expect(find.text('Tap Code Core'), findsWidgets);
    await tapText(tester, '版本与更新');
    await openCoreTab(tester);
    expect(find.text('本设备 · 当前设备的显示、通知与版本更新'), findsOneWidget);
    expect(find.text('中转连接仅可查看版本。请直接连接以管理执行内核。'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('关闭').last);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(const SizedBox());
    workspace.dispose();
    workspace.space.dispose();
    workspace.remote.dispose();
    servers.dispose();
    prefs.dispose();
  });

  for (final desktop in [false, true]) {
    for (final brightness in Brightness.values) {
      testWidgets('中轉：本设备区始终可开并直接保存，服务器区仅显示适用分类与服务器版本（${desktop ? '電腦' : '手機'}，${brightness.name}）', (tester) async {
        final opened = await open(tester, desktop: desktop, brightness: brightness, themeOverlay: true);
        final api = opened.workspace.relayApi;
        api.extra = (method, path, _) => switch ((method, path)) {
          ('GET', '/system/update') => {
            'available': true,
            'canRestart': true,
            'installed': {'version': '0.4.8', 'web': '37', 'server': '28'},
            'download': {'state': 'ready', 'version': '0.4.9'},
            'latest': {'version': '0.4.9', 'newer': true},
            'previous': {'release': 'prev', 'version': '0.4.7'},
          },
          _ => null,
        };
        final picker = find.bySemanticsLabel('查看哪台服务器的设置');
        await tester.ensureVisible(picker);
        await tester.pumpAndSettle();
        await tester.tap(picker);
        await tester.pumpAndSettle();
        await tester.tap(find.bySemanticsLabel('nas-01'));
        await tester.pumpAndSettle();

        // 伺服器區不支援中轉的分類預設收起在「还有 N 项仅直接连接可用」折疊區內，展開後顯示並停用，再點可收合。
        final plugins = find.bySemanticsLabel('插件，仅直接连接可用');
        final unavailableToggle = find.bySemanticsLabel('还有 4 项仅直接连接可用');
        expect(plugins, findsNothing);
        await tester.ensureVisible(unavailableToggle);
        await tester.pumpAndSettle();
        expect(unavailableToggle, findsOneWidget);
        await tester.tap(unavailableToggle);
        await tester.pumpAndSettle();
        expect(plugins, findsOneWidget);
        final pluginSemantics = tester.getSemantics(plugins).getSemanticsData();
        expect(pluginSemantics.hasAction(SemanticsAction.tap), isFalse);
        await tester.tap(unavailableToggle);
        await tester.pumpAndSettle();
        expect(plugins, findsNothing);

        // 本設備區的「外观」在中轉時仍可打開、修改字號並即時保存至本機 Prefs。
        expect(find.bySemanticsLabel('外观，仅直接连接可用'), findsNothing);
        if (!desktop) {
          await tapText(tester, '外观');
        }
        // 中轉時「外观」不顯示打不開的「主题商店」虛線入口。
        expect(find.descendant(of: find.byType(SectionPane), matching: find.text('主题商店')), findsNothing);
        expect(find.bySemanticsLabel('放大界面'), findsOneWidget);
        await tester.tap(find.bySemanticsLabel('放大界面'));
        await tester.pumpAndSettle();
        expect(opened.prefs.uiSize(touch: !desktop), desktop ? 15 : 14);
        if (desktop) {
          final search = find.byType(EditableText).first;
          await tester.enterText(search, '执行内核');
          await tester.pumpAndSettle();
          expect(find.textContaining('当前版本'), findsAtLeastNWidgets(1));
          await tester.enterText(search, '重启内核');
          await tester.pumpAndSettle();
          expect(find.text('未找到匹配的设置项'), findsOneWidget);
          await tester.enterText(search, '界面字体');
          await tester.pumpAndSettle();
          expect(find.text('界面字体'), findsAtLeastNWidgets(2));
          await tester.enterText(search, '插件市场');
          await tester.pumpAndSettle();
          expect(find.text('未找到匹配的设置项'), findsOneWidget);
          await tester.enterText(search, '回到上一版');
          await tester.pumpAndSettle();
          expect(find.text('未找到匹配的设置项'), findsOneWidget);
          await tester.enterText(search, '');
          await tester.pumpAndSettle();
        } else {
          await tester.tap(find.bySemanticsLabel('返回设置'));
          await tester.pumpAndSettle();
        }

        // 客戶端資訊屬於裝置，不因查看中轉而停用或借用對方的版本，中轉那一台的執行內核版本在另一個標籤頁。
        await tapText(tester, '版本与更新');
        expect(find.text('客户端更新', findRichText: true), findsOneWidget);
        expect(find.text('前往发布页面'), findsOneWidget);
        // 額外留一份新的預覽供檢查，既有黃金圖仍照舊逐像素比對。
        if (Platform.environment['TAP_RELAY_SETTINGS_SHOTS'] case final directory?) {
          await expectLater(
            find.byType(Navigator),
            matchesGoldenFile('$directory/${desktop ? 'desktop' : 'mobile'}-${brightness.name}.png'),
          );
        }
        await openCoreTab(tester);
        expect(find.text('正在通过中转查看「nas-01」的设置。其余服务器分类仅在直接连接时可用。'), findsOneWidget);
        expect(find.textContaining('0.4.8'), findsAtLeastNWidgets(1));
        expect(find.text('中转连接仅可查看版本。请直接连接以管理执行内核。'), findsOneWidget);
        for (final label in ['本机执行内核', '更新此应用', '下载更新', '应用', '重启执行内核', '回到上一版']) {
          expect(find.text(label), findsNothing);
        }
        expect(
          api.requests.where((request) => request.$2 == '/system/update'),
          everyElement(equals(('GET', '/system/update', null))),
        );
        // 中轉閒置、再被其他裝置移除時，留在剛看的範圍，不能默默變成直連的更新頁。
        const idle = '连续5分钟未打开此服务器的会话，已自动断开连接';
        opened.workspace.relayLinkChanged(Link.disconnected, idle);
        await tester.pumpAndSettle();
        expect(find.text(idle), findsOneWidget);
        opened.workspace.relayChanged(state: 'disconnected', error: idle);
        await tester.pumpAndSettle();
        expect(find.text(idle), findsOneWidget);
        opened.workspace.relayChanged();
        await tester.pumpAndSettle();
        expect(find.text('此中转连接已移除。'), findsOneWidget);
        expect(find.textContaining('0.4.8'), findsNothing);
        expect(find.text('下载更新'), findsNothing);
        expect(opened.workspace.api.requests.where((request) => request.$2 == '/system/update'), isEmpty);
        if (!desktop) {
          await tester.tap(find.bySemanticsLabel('返回设置'));
          await tester.pumpAndSettle();
        }
        await tester.ensureVisible(picker);
        await tester.pumpAndSettle();
        await tester.tap(picker);
        await tester.pumpAndSettle();
        await tester.tap(find.bySemanticsLabel('本机'));
        await tester.pumpAndSettle();
        expect(plugins, findsNothing);
        expect(unavailableToggle, findsNothing);
        if (!desktop) await tapText(tester, '版本与更新');
        await openCoreTab(tester);
        expect(find.text('下载更新'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('中轉時可查看並同步中轉伺服器的模型價格，且伺服器端插件草稿在中轉下不被誤存', (tester) async {
    final opened = await open(tester, desktop: true);
    var relaySynced = false;
    opened.workspace.relayApi.extra = (method, path, _) {
      if (path.startsWith('/usage')) {
        return {
          'generatedAt': _now,
          'from': '2026-10-14',
          'to': '2026-11-12',
          'days': const [],
          'byModel': const [],
          'byProject': const [],
          'sessions': const [],
          'totals': {
            'today': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': 0.0},
            'week': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': 0.0},
            'month': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': relaySynced ? 12.5 : 0.0},
          },
          'costPartial': false,
        };
      }
      if (method == 'GET' && path == '/prices') {
        return {'synced': false, 'builtinDate': '2026-11-10', 'source': 'raw.githubusercontent.com'};
      }
      if (method == 'POST' && path == '/prices/sync') {
        relaySynced = true;
        return {
          'synced': true,
          'syncedAt': _now,
          'count': 148,
          'from': 'raw.githubusercontent.com',
          'builtinDate': '2026-11-10',
          'source': 'raw.githubusercontent.com',
        };
      }
      return null;
    };

    await tester.tap(find.bySemanticsLabel('查看哪台服务器的设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('nas-01'));
    await tester.pumpAndSettle();

    // 中轉下搜尋「价格」可打開「用量统计 · nas-01」，點擊「同步」送到中轉 relayApi 而非本機 api。
    await tester.enterText(find.byType(EditableText).first, '价格');
    await tester.pumpAndSettle();
    expect(find.text('nas-01 · 用量统计 · API 标价同步'), findsOneWidget);
    await tapText(tester, '模型价格');
    expect(find.text('用量统计 · nas-01'), findsOneWidget);
    await tapText(tester, '同步');
    expect(opened.workspace.relayApi.requests.any((r) => r.$1 == 'POST' && r.$2 == '/prices/sync'), isTrue);
    expect(opened.workspace.api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/prices/sync'), isFalse);
    expect(find.textContaining('已同步 148 个模型'), findsOneWidget);
  });

  for (final desktop in [false, true]) {
    testWidgets('中轉取不到伺服器名稱時，${desktop ? '電腦' : '手機'}四組大區標頭與麵包屑不帶空括號', (tester) async {
      final opened = await open(tester, desktop: desktop);
      opened.workspace.remote.remote = RemoteServer.fromJson({...opened.workspace.api.servers.first, 'name': '   '});
      final controller = SettingsScope.read(tester.element(find.byType(ServerPicker)));
      controller.pick('r1');
      await tester.pumpAndSettle();
      expect(find.textContaining('（）'), findsNothing);
      expect(find.text('Tap Code Core'), findsWidgets);
    });
  }

  for (final desktop in [false, true]) {
    testWidgets('网页版（!allowDirectConnect）在${desktop ? '電腦側欄' : '手機首頁'}與搜尋均不顯示直連區塊，舊 id 轉開「服务器与连接」', (tester) async {
      await open(tester, desktop: desktop, allowDirectConnect: false, targetId: 'saved-servers');
      expect(find.text('已保存的服务器'), findsNothing);
      expect(find.text('此设备保存的其他直连服务器'), findsNothing);
      expect(find.text('添加服务器'), findsOneWidget);
      if (!desktop) {
        await tester.tap(find.bySemanticsLabel('返回设置'));
        await tester.pumpAndSettle();
        expect(find.text('已保存的服务器'), findsNothing);
      }
      await tester.enterText(find.byType(EditableText).first, '服务器');
      await tester.pumpAndSettle();
      expect(find.text('已保存的服务器'), findsNothing);
      expect(find.text('服务器与连接'), findsWidgets);
    });
  }

  for (final desktop in [false, true]) {
    testWidgets('${desktop ? '電腦' : '手機'}設定搜尋框與日誌搜尋框在實際點擊與語意點擊時均能聚焦', (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await open(
          tester,
          desktop: desktop,
          extra: (_, path, _) => path.startsWith('/logs') ? {'entries': const <Object>[]} : null,
        );
        EditableText searchEditable() => tester.widget<EditableText>(find.byType(EditableText).first);
        expect(searchEditable().focusNode.hasFocus, isFalse);
        // 確認整個設定頁僅有單一「搜索设置」文字欄位語意節點，螢幕閱讀器不會重複唸兩次。
        expect(find.semantics.byLabel('搜索设置'), findsOne);
        expect(find.semantics.byFlag(SemanticsFlag.isTextField), findsOne);
        final searchSemData = tester.getSemantics(find.byType(EditableText).first).getSemanticsData();
        expect(searchSemData.hasAction(SemanticsAction.tap), isTrue);

        // 實際滑鼠／觸控點擊聚焦。
        await tester.tap(find.bySemanticsLabel('搜索设置'));
        await tester.pump();
        expect(searchEditable().focusNode.hasFocus, isTrue);

        // 失焦後以無障礙語意動作（網頁語意模式與螢幕閱讀器）點擊聚焦。
        searchEditable().focusNode.unfocus();
        await tester.pump();
        expect(searchEditable().focusNode.hasFocus, isFalse);
        tester.semantics.tap(find.semantics.byLabel('搜索设置'));
        await tester.pump();
        expect(searchEditable().focusNode.hasFocus, isTrue);

        // 進入「日志」頁驗證「搜索日志」僅有單一文字欄位語意節點，且點擊與語意點擊皆可聚焦。
        searchEditable().focusNode.unfocus();
        await tester.pump();
        if (desktop) {
          await tester.drag(find.text('对话解析'), const Offset(0, -280));
          await tester.pumpAndSettle();
        } else {
          await tester.drag(find.text('外观'), const Offset(0, -480));
          await tester.pumpAndSettle();
        }
        await tapText(tester, '日志');
        await tester.pumpAndSettle();

        expect(find.semantics.byLabel('搜索日志'), findsOne);
        expect(find.semantics.byFlag(SemanticsFlag.isTextField), desktop ? findsNWidgets(2) : findsOne);
        final logInputFinder = desktop ? find.byType(EditableText).last : find.byType(EditableText);
        EditableText logEditable() => tester.widget<EditableText>(logInputFinder);
        expect(logEditable().focusNode.hasFocus, isFalse);
        expect(tester.getSemantics(logInputFinder).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
        await tester.tap(find.bySemanticsLabel('搜索日志'));
        await tester.pump();
        expect(logEditable().focusNode.hasFocus, isTrue);

        logEditable().focusNode.unfocus();
        await tester.pump();
        expect(logEditable().focusNode.hasFocus, isFalse);
        tester.semantics.tap(find.semantics.byLabel('搜索日志'));
        await tester.pump();
        expect(logEditable().focusNode.hasFocus, isTrue);
      } finally {
        handle.dispose();
      }
    });
  }

  for (final desktop in [false, true]) {
    testWidgets('${desktop ? '電腦' : '手機'}：設定搜尋框逐字輸入時，輸入欄在讀屏樹裡的位置不變', (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await open(tester, desktop: desktop);
        await expectFieldStaysPut(tester, find.byType(EditableText).first, ['z', 'zh', 'zhuan', '']);
      } finally {
        handle.dispose();
      }
    });
  }

  testWidgets('電腦版設定左側欄捲動分類清單時，搜尋框固定在頂端不捲走，伺服器選擇器隨伺服器分組捲動', (tester) async {
    await open(tester, desktop: true);
    final pickerBefore = tester.getRect(find.byType(ServerPicker));
    final searchBefore = tester.getRect(find.bySemanticsLabel('搜索设置').first);
    final perfRect = tester.getRect(find.bySemanticsLabel(RegExp(r'^性能')));
    final agentHeaderRect = tester.getRect(find.bySemanticsLabel('分类：Agent 与对话，4项'));
    // 伺服器選擇器置於「本设备」與伺服器分組之間。
    expect(pickerBefore.top, greaterThan(perfRect.bottom));
    expect(pickerBefore.bottom, lessThan(agentHeaderRect.top));

    await tester.drag(find.text('对话解析'), const Offset(0, -260));
    await tester.pumpAndSettle();

    final pickerAfter = tester.getRect(find.byType(ServerPicker));
    final searchAfter = tester.getRect(find.bySemanticsLabel('搜索设置').first);
    expect(searchAfter.top, moreOrLessEquals(searchBefore.top, epsilon: 0.01));
    expect(pickerAfter.top, lessThan(pickerBefore.top));

    // 捲動到底部後直接點擊頂部搜尋框仍可立即聚焦。
    await tester.tap(find.bySemanticsLabel('搜索设置').first);
    await tester.pump();
    expect(tester.widget<EditableText>(find.byType(EditableText).first).focusNode.hasFocus, isTrue);
  });

  testWidgets('手機推入子頁蓋住首頁時排除底層搜尋框語意與輸入元件，返回後恢復並可點擊聚焦', (tester) async {
    await open(tester, desktop: false);
    expect(find.bySemanticsLabel('搜索设置'), findsWidgets);
    expect(find.byType(EditableText), findsOneWidget);

    await tapText(tester, '外观');
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('搜索设置'), findsNothing);
    expect(find.byType(EditableText), findsNothing);

    await tester.tap(find.bySemanticsLabel('返回设置'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('搜索设置'), findsWidgets);
    expect(find.byType(EditableText), findsOneWidget);
    await tester.ensureVisible(find.bySemanticsLabel('搜索设置').first);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('搜索设置').first);
    await tester.pump();
    expect(tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isTrue);
  });

  for (final desktop in [false, true]) {
    testWidgets('设置 → 执行机器（${desktop ? '电脑' : '手机'}）：本机直接内嵌模型价格管理，支持自动更新开关、来源切换、同步与恢复', (tester) async {
      var synced = false;
      var autoSync = true;
      var preferredSource = 'models.dev';

      Map<String, dynamic> statusJson() => {
        'synced': synced,
        'builtinDate': '2026-11-26',
        'source': preferredSource == 'litellm' ? 'LiteLLM' : 'models.dev',
        'preferredSource': preferredSource,
        'autoSync': autoSync,
        'customUrl': false,
        if (synced) ...{
          'syncedAt': _now,
          'count': 168,
          'from': preferredSource == 'litellm' ? 'LiteLLM' : 'models.dev',
        },
      };

      final opened = await open(
        tester,
        desktop: desktop,
        section: SectionId.machine,
        extra: (method, path, body) {
          if (method == 'GET' && path == '/prices') return statusJson();
          if (method == 'PATCH' && path == '/prices') {
            final map = body as Map<String, dynamic>;
            if (map.containsKey('autoSync')) autoSync = map['autoSync'] == true;
            if (map.containsKey('preferredSource')) preferredSource = map['preferredSource'] as String;
            return statusJson();
          }
          if (method == 'POST' && path == '/prices/sync') {
            synced = true;
            return statusJson();
          }
          if (method == 'DELETE' && path == '/prices') {
            synced = false;
            autoSync = false;
            return statusJson();
          }
          return null;
        },
      );

      expect(find.text('模型价格'), findsOneWidget);
      expect(find.text('当前价格表'), findsOneWidget);
      expect(find.text('内置价格（2026-11-26 核对）'), findsOneWidget);
      expect(find.text('每日自动更新'), findsOneWidget);
      expect(find.text('价格来源'), findsOneWidget);

      // 切換價格來源至 LiteLLM：送出 PATCH /prices。
      await tapText(tester, 'LiteLLM');
      expect(
        opened.workspace.api.requests.any(
          (r) => r.$1 == 'PATCH' && r.$2 == '/prices' && (r.$3 as Map)['preferredSource'] == 'litellm',
        ),
        isTrue,
      );

      // 關閉每日自動更新：送出 PATCH /prices。
      await tapText(tester, '每日自动更新');
      expect(
        opened.workspace.api.requests.any(
          (r) => r.$1 == 'PATCH' && r.$2 == '/prices' && (r.$3 as Map)['autoSync'] == false,
        ),
        isTrue,
      );

      // 點擊「同步」：送出 POST /prices/sync，並出現「恢复内置价格」。
      await tapText(tester, '同步');
      expect(opened.workspace.api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/prices/sync'), isTrue);
      expect(find.textContaining('已同步 168 个模型'), findsOneWidget);
      expect(find.textContaining('来源 LiteLLM'), findsOneWidget);
      expect(find.text('恢复内置价格'), findsOneWidget);

      // 點擊「恢复」：送出 DELETE /prices，回到內置價格表。
      await tapText(tester, '恢复');
      expect(opened.workspace.api.requests.any((r) => r.$1 == 'DELETE' && r.$2 == '/prices'), isTrue);
      expect(find.text('内置价格（2026-11-26 核对）'), findsOneWidget);
      expect(find.text('恢复内置价格'), findsNothing);
    });
  }

  testWidgets('设置 → 执行机器：切换至中转服务器时自动改用中转 API 重新加载并操作模型价格，绝不串到本机 API', (tester) async {
    var relaySynced = false;
    var relayAutoSync = true;
    var relayPreferredSource = 'models.dev';

    Map<String, dynamic> relayStatusJson() => {
      'synced': relaySynced,
      'builtinDate': '2026-11-26',
      'source': relayPreferredSource == 'litellm' ? 'LiteLLM' : 'models.dev',
      'preferredSource': relayPreferredSource,
      'autoSync': relayAutoSync,
      'customUrl': false,
      if (relaySynced) ...{
        'syncedAt': _now,
        'count': 202,
        'from': relayPreferredSource == 'litellm' ? 'LiteLLM' : 'models.dev',
      },
    };

    final opened = await open(
      tester,
      desktop: true,
      section: SectionId.machine,
      extra: (method, path, body) {
        if (method == 'GET' && path == '/prices') {
          return {
            'synced': true,
            'syncedAt': _now,
            'count': 111,
            'from': 'models.dev',
            'builtinDate': '2026-11-26',
            'source': 'models.dev',
            'preferredSource': 'models.dev',
            'autoSync': true,
            'customUrl': false,
          };
        }
        return null;
      },
    );
    opened.workspace.relayApi.extra = (method, path, body) {
      if (method == 'GET' && path == '/prices') return relayStatusJson();
      if (method == 'PATCH' && path == '/prices') {
        final map = body as Map<String, dynamic>;
        if (map.containsKey('autoSync')) relayAutoSync = map['autoSync'] == true;
        if (map.containsKey('preferredSource')) relayPreferredSource = map['preferredSource'] as String;
        return relayStatusJson();
      }
      if (method == 'POST' && path == '/prices/sync') {
        relaySynced = true;
        return relayStatusJson();
      }
      return null;
    };

    // 本機顯示 111 個模型。
    expect(find.textContaining('已同步 111 个模型'), findsOneWidget);
    opened.workspace.api.requests.clear();
    opened.workspace.relayApi.requests.clear();

    // 切換到中轉伺服器 nas-01：自動重載中轉的 /prices，改顯示中轉內置價格。
    await tester.tap(find.bySemanticsLabel('查看哪台服务器的设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('nas-01'));
    await tester.pumpAndSettle();
    expect(opened.workspace.relayApi.requests.any((r) => r.$1 == 'GET' && r.$2 == '/prices'), isTrue);
    expect(opened.workspace.api.requests.any((r) => r.$2 == '/prices'), isFalse);
    expect(find.text('内置价格（2026-11-26 核对）'), findsOneWidget);
    expect(find.textContaining('已同步 111 个模型'), findsNothing);

    // 在中轉「执行机器」頁直接同步與切換開關：全數送往 relayApi，本機 api 零寫入。
    await tapText(tester, '同步');
    expect(opened.workspace.relayApi.requests.any((r) => r.$1 == 'POST' && r.$2 == '/prices/sync'), isTrue);
    expect(opened.workspace.api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/prices/sync'), isFalse);
    expect(find.textContaining('已同步 202 个模型'), findsOneWidget);

    await tapText(tester, '每日自动更新');
    expect(
      opened.workspace.relayApi.requests.any(
        (r) => r.$1 == 'PATCH' && r.$2 == '/prices' && (r.$3 as Map)['autoSync'] == false,
      ),
      isTrue,
    );
    expect(opened.workspace.api.requests.any((r) => r.$1 == 'PATCH' && r.$2 == '/prices'), isFalse);

    // 切回本機：重新載入本機價格，不殘留中轉狀態。
    await tester.tap(find.bySemanticsLabel('查看哪台服务器的设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('本机'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已同步 111 个模型'), findsOneWidget);
    expect(find.textContaining('已同步 202 个模型'), findsNothing);
  });

  testWidgets('设置 → 执行机器：旧后端不具备 prices 能力时隐藏模型价格区块与搜索项', (tester) async {
    await open(
      tester,
      desktop: true,
      section: SectionId.machine,
      extra: (method, path, body) {
        if (method == 'GET' && path == '/info') {
          return {
            'host': 'myus1',
            'backendId': 'deadbeef12345678',
            'user': {'name': 'dev', 'root': false},
            'agents': const [],
            'capabilities': {'prices': false},
          };
        }
        return null;
      },
    );
    expect(find.text('模型价格'), findsNothing);
    expect(find.text('当前价格表'), findsNothing);

    await tester.enterText(find.byType(EditableText).first, '价格');
    await tester.pumpAndSettle();
    expect(find.text('未找到匹配的设置项'), findsOneWidget);
  });

  testWidgets('设置 → 执行内核：开发环境独立开关控制开发版频道，并支持中英文更新日志切换', (tester) async {
    var channel = 'preview';
    var devEnabled = false;
    var devRepo = '';
    var hasToken = false;
    var channelSwitch = false;
    Map<String, Object?> statusPayload() => {
      'available': true,
      'channel': channel,
      'dev': {'enabled': devEnabled, 'repo': devRepo, 'hasToken': hasToken},
      'installed': {'version': 'pre-0.0.4', 'channel': 'preview', 'webVersion': 'pre-0.0.4'},
      'check': {'checkedAt': _now - 60000},
      'latest': {
        'version': channel == 'dev' ? 'dev-0.0.5' : 'pre-0.0.1',
        'channel': channel,
        'newer': true,
        'channelSwitch': channelSwitch,
        'restart': true,
        'size': 9437184,
        'releaseNotesZh': '## ${channel == 'dev' ? 'dev-0.0.5' : 'pre-0.0.1'} · 12月19日\n\n- 私有开发版测试发布。',
        'releaseNotesEn': '## ${channel == 'dev' ? 'dev-0.0.5' : 'pre-0.0.1'} · Dec 19\n\n- Private dev build release.',
      },
      'download': {'state': 'idle'},
    };

    final opened = await open(
      tester,
      desktop: true,
      section: SectionId.update,
      extra: (method, path, body) {
        if (method == 'GET' && path == '/system/update') return statusPayload();
        if (method == 'PUT' && path == '/system/update/dev') {
          final map = (body! as Map).cast<String, Object?>();
          devEnabled = map['enabled'] == true;
          if (map['repo'] case final String repo when repo.isNotEmpty) {
            devRepo = repo.replaceFirst('https://github.com/', '');
          }
          if (map['clearToken'] == true) {
            hasToken = false;
          } else if (map['token'] case final String token when token.isNotEmpty) {
            hasToken = true;
          }
          if (!devEnabled && channel == 'dev') {
            channel = 'preview';
            channelSwitch = false;
          }
          return statusPayload();
        }
        if (method == 'PUT' && path == '/system/update/channel') {
          final map = (body! as Map).cast<String, Object?>();
          channel = map['channel'] as String;
          channelSwitch = channel != 'preview';
          return statusPayload();
        }
        return null;
      },
    );

    await openCoreTab(tester);
    // 頂部首先展示「更新频道与开发源」，緊接「版本更新」在下方；未开启开发环境时仅展示正式版与预览版。
    expect(tester.getRect(find.text('更新频道与开发源')).top, lessThan(tester.getRect(find.text('版本更新')).top));
    expect(find.text('正式版'), findsWidgets);
    expect(find.text('预览版'), findsWidgets);
    expect(find.text('开发版'), findsNothing);

    // 更新日志默认中文，切换为 English 后独立显示纯英文日志。
    expect(find.text('私有开发版测试发布。'), findsOneWidget);
    expect(find.text('Private dev build release.'), findsNothing);
    await tapText(tester, 'English');
    expect(find.text('Private dev build release.'), findsOneWidget);
    expect(find.text('私有开发版测试发布。'), findsNothing);
    await tapText(tester, '中文');
    expect(find.text('私有开发版测试发布。'), findsOneWidget);

    // 开启「启用开发环境」并保存配置：一步自动收合为单行摘要并自动切换至「开发版」频道。
    await tapText(tester, '启用开发环境');
    expect(find.text('保存配置'), findsOneWidget);
    await tester.enterText(
      find.descendant(of: find.bySemanticsLabel('私有仓库地址'), matching: find.byType(EditableText)),
      'https://github.com/example/tap-code',
    );
    await tester.enterText(
      find.descendant(of: find.bySemanticsLabel('GitHub 访问令牌'), matching: find.byType(EditableText)),
      'ghp_test_secret_token',
    );
    await tapText(tester, '保存配置');

    final putDev = opened.workspace.api.requests.where((r) => r.$1 == 'PUT' && r.$2 == '/system/update/dev').single;
    expect(putDev.$3, {
      'enabled': true,
      'repo': 'https://github.com/example/tap-code',
      'token': 'ghp_test_secret_token',
    });
    expect(find.text('保存配置'), findsNothing);
    expect(find.text('example/tap-code'), findsOneWidget);
    expect(find.text('令牌已保存'), findsOneWidget);
    expect(find.text('维护配置'), findsOneWidget);

    // 首次保存开发环境配置后已自动切换至「开发版」频道，展示「开发版 0.0.5」。
    expect(find.text('开发版'), findsOneWidget);
    expect(channel, 'dev');
    expect(find.textContaining('开发版 0.0.5'), findsWidgets);
    expect(find.textContaining('预览版 0.0.5'), findsNothing);
    expect(find.textContaining('开发版 pre-'), findsNothing);

    // 点击「维护配置」可重新展开表单，验证明文令牌输入框已清空并支持「清除令牌」与「取消」收起。
    await tapText(tester, '维护配置');
    expect(find.text('清除令牌'), findsOneWidget);
    final tokenField = tester.widget<EditableText>(
      find.descendant(of: find.bySemanticsLabel('GitHub 访问令牌'), matching: find.byType(EditableText)),
    );
    expect(tokenField.controller.text, isEmpty);
    await tapText(tester, '取消');
    expect(find.text('维护配置'), findsOneWidget);

    // 切换回正式版：跨频道切换清晰展示「下载并切换」，开发环境仍保持开启。
    await tapText(tester, '正式版');
    expect(channel, 'stable');
    expect(find.text('下载并切换'), findsOneWidget);
    expect(find.text('开发版'), findsOneWidget);
  });

  testWidgets('客户端更新频道：开发版客户端首帧直接显示开发版选项，不延迟跳出', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    debugClientBuild = '810';
    debugClientVersion = 'pre-0.0.7';
    debugOwnClientChannel = 'dev';
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      debugClientBuild = null;
      debugClientVersion = null;
      debugOwnClientChannel = null;
    });

    final slowSummary = Completer<Map<String, Object?>>();
    await open(
      tester,
      desktop: true,
      section: SectionId.about,
      extra: (method, path, _) {
        if (method == 'GET' && path == '/system/update/summary') return slowSummary.future;
        return null;
      },
    );
    final clientSeg = find.byWidgetPredicate((w) => w is SettingsSeg<String> && w.label == '客户端更新频道');
    expect(clientSeg, findsOneWidget);
    expect(find.descendant(of: clientSeg, matching: find.text('开发版')), findsOneWidget);
    slowSummary.complete({
      'available': true,
      'channel': 'dev',
      'dev': {'enabled': true, 'repo': 'example/tap-code', 'hasToken': true},
      'download': {'state': 'idle'},
    });
    await tester.pumpAndSettle();
    expect(find.text('开发版'), findsOneWidget);
  });

  testWidgets('客户端更新频道：与执行内核开发环境完全独立，本机开启客户端开发环境后才解锁客户端开发版', (tester) async {
    DirectClientUpdater.debugReset();
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    debugClientBuild = '810';
    debugClientVersion = '0.1';
    debugOwnClientChannel = 'stable';
    addTearDown(() {
      DirectClientUpdater.debugReset();
      debugDefaultTargetPlatformOverride = null;
      debugClientBuild = null;
      debugClientVersion = null;
      debugOwnClientChannel = null;
    });

    final opened = await open(
      tester,
      desktop: true,
      section: SectionId.about,
      extra: (method, path, _) {
        if (method == 'GET' && path == '/system/update') {
          return {
            'available': true,
            'channel': 'preview',
            'dev': {'enabled': true, 'repo': 'example/tap-code-core', 'hasToken': true},
            'download': {'state': 'idle'},
          };
        }
        return null;
      },
    );
    // 執行內核已開啟開發版，但本機客戶端尚未開啟開發環境：頂部「客户端更新频道」僅有正式版與預覽版，不因內核而解鎖。
    final clientSeg = find.byWidgetPredicate((w) => w is SettingsSeg<String> && w.label == '客户端更新频道');
    expect(clientSeg, findsOneWidget);
    expect(find.descendant(of: clientSeg, matching: find.text('开发版')), findsNothing);
    expect(opened.prefs.serverDevUnlocked('b1'), isTrue);
    expect(opened.prefs.isClientDevUnlocked, isFalse);

    // 開啟本機客戶端開發環境後，「客户端更新频道」立即出現「开发版」，且全程不呼叫內核 /system/update/dev。
    opened.prefs
      ..clientDevEnabled = true
      ..clientDevRepo = 'example/tap-code-client';
    await tester.pumpAndSettle();
    expect(find.descendant(of: clientSeg, matching: find.text('开发版')), findsOneWidget);
    expect(opened.workspace.api.requests.where((r) => r.$2 == '/system/update/dev'), isEmpty);
  });
}

class _LoopbackFakeSpace extends ServerSpace {
  _LoopbackFakeSpace(this.fake, super.server);

  final FakeApi fake;

  @override
  Api get api => fake;
}

class _CustomRootWorkspace extends Workspace {
  _CustomRootWorkspace(super.servers, this.root);

  final ServerSpace root;

  @override
  List<ServerSpace> get spaces => [root];

  @override
  List<ServerSpace> get relays => const [];

  @override
  List<Session> get sessions => const [];

  @override
  Future<void> reloadServers() async {}
}
