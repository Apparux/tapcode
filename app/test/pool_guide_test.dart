// 共享文件夹使用引导（logic/pool_guide.dart、settings/pool_guide_page.dart、PoolPage 与 NewDraft「执行位置」选单）测试：
// 1. 纯数据：四段结构、三步摘要、不含仓库链接。
// 2. 「共享文件夹」页：无共享且无副本时显示三步摘要与「使用说明」入口；已有共享或已有副本时不显示三步摘要；电脑与手机皆可打开 PoolGuidePage。
// 3. 新会话「执行位置」选单：尚未授权任何远端时在「远程执行内核」上方显示提示，授权后隐藏；选单底部「使用说明」打开同一个 PoolGuidePage（手机由右侧 PageRoute 推入）。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/pool_guide.dart';
import 'package:tap_code/logic/servers.dart';
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/settings/pool_guide_diagrams.dart';
import 'package:tap_code/pages/settings/pool_guide_page.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart' show Opener;
import 'settings_test.dart' show FakeSpace, FakeWorkspace, fakeInfo;
import 'test_now.dart';

class _PoolTestSpace extends FakeSpace {
  _PoolTestSpace(super.fake);

  @override
  void listen(void Function(Map<String, dynamic> message) listener) {}

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) {}
}

class _PoolWorkspace extends FakeWorkspace {
  _PoolWorkspace(super.servers);

  late final _PoolTestSpace poolSpace = _PoolTestSpace(api);

  @override
  List<ServerSpace> get spaces => [poolSpace];
}

class _StubApi extends Api {
  _StubApi(this.handler, {String address = 'http://local', String base = '/api/v1'}) : super(address, 'tok', base);

  final Object? Function(String method, String path, Object? body) handler;

  Future<T> _run<T>(String method, String path, Object? body) async {
    final result = handler(method, path, body);
    if (result is ApiError) throw result;
    return jsonDecode(jsonEncode(result)) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _run<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _run<T>('POST', path, body ?? const {});
}

class _DraftSpace extends ServerSpace {
  _DraftSpace(this.stubApi, {String id = 'local', String name = '本机', super.relay, RemoteServer? remoteInfo})
    : super(Server(id: id, name: name, address: stubApi.address, token: 'tok')) {
    if (remoteInfo != null) remote = remoteInfo;
  }

  final _StubApi stubApi;

  @override
  Api get api => stubApi;

  @override
  Future<void> reloadProjects() async {}
}

class _DraftWorkspace extends Workspace {
  _DraftWorkspace({required this.localSpace, this.relaySpaces = const []}) : super(Servers(MemoryStore()));

  final _DraftSpace localSpace;
  final List<_DraftSpace> relaySpaces;

  @override
  ServerSpace? get hostSpace => localSpace;

  @override
  List<ServerSpace> get relays => relaySpaces;

  @override
  List<ServerSpace> get spaces => [localSpace, ...relaySpaces];

  @override
  Future<void> reloadServers() async {}
}

Future<void> _openPoolSettings(
  WidgetTester tester, {
  bool desktop = true,
  List<Map<String, Object?>> shares = const [],
  List<Map<String, Object?>> replicas = const [],
}) async {
  final servers = Servers(
    MemoryStore([Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
  );
  await servers.load();
  final workspace = _PoolWorkspace(Servers(MemoryStore()));
  workspace.poolSpace.server = Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1');
  workspace.poolSpace.capabilities = const {'kernelPool': true};
  workspace.api.extra = (method, path, body) {
    if (method == 'GET' && path == '/info') {
      return fakeInfo(capabilities: const {'kernelPool': true});
    }
    if (method == 'GET' && path == '/pool/shares') {
      return {'shares': shares, 'writable': true};
    }
    if (method == 'GET' && path == '/pool/peers') {
      return {'peers': <Object>[]};
    }
    if (method == 'GET' && path == '/pool/replicas') {
      return {'replicas': replicas, 'servers': <Object>[], 'writable': true};
    }
    return null;
  };
  tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
      builder: (context, child) => UiScale(
        touch: !desktop,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: Builder(
        builder: (context) => Opener(
          open: (ctx) => showSettings(
            ctx,
            workspace: workspace,
            prefs: Prefs.memory(),
            servers: servers,
            section: SectionId.sharedFolders,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump(const Duration(milliseconds: 100));
}

Future<void> _pumpDraftWithRemote(WidgetTester tester, {required bool desktop, required bool authorized}) async {
  tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  final localApi = _StubApi((method, path, body) {
    final uri = Uri.parse(path);
    switch ((method, uri.path)) {
      case ('GET', '/pool/replicas'):
        return {'writable': true, 'servers': <Object>[], 'replicas': <Object>[]};
      case ('GET', '/pool/shares'):
        return {
          'writable': true,
          'shares': authorized
              ? [
                  {
                    'id': 'share-1',
                    'name': 'local-app',
                    'path': '/home/dev/local-app',
                    'state': 'active',
                    'useGitignore': true,
                    'peers': ['backend-b1'],
                  },
                ]
              : <Object>[],
        };
      case ('GET', '/pool/peers'):
        return {
          'peers': [
            {
              'backendId': 'backend-b1',
              'name': 'build-01',
              'serverId': 'srv-b1',
              'reverseCapable': true,
              'connected': true,
              'deviceValid': true,
            },
          ],
        };
      case ('GET', '/projects/p1/worktree/bases'):
        return {
          'repo': true,
          'commits': true,
          'branch': 'main',
          'branches': ['main'],
        };
      case ('GET', '/projects/p1/commands'):
        return {'commands': <Object>[]};
      case ('GET', '/agents/claude/models'):
        return {
          'models': [
            {'id': 'sonnet', 'name': 'Claude Sonnet', 'efforts': <Object>[]},
          ],
          'default': {'model': 'sonnet', 'modelName': 'Claude Sonnet'},
        };
    }
    return const <String, Object?>{};
  });

  final remoteApi = _StubApi((_, _, _) => const <String, Object?>{}, base: '/api/v1/servers/srv-b1/api');
  final localSpace = _DraftSpace(localApi)
    ..capabilities = const {'kernelPool': true, 'kernelPoolReverse': true}
    ..projects = const [Project(id: 'p1', name: 'local-app', path: '/home/dev/local-app')]
    ..agents = const [
      {'id': 'claude', 'name': 'Claude Code', 'available': true},
    ];
  final b1Space = _DraftSpace(
    remoteApi,
    id: 'srv-b1',
    name: 'build-01',
    relay: 'srv-b1',
    remoteInfo: const RemoteServer(
      id: 'srv-b1',
      name: 'build-01',
      url: 'https://bero.example.com',
      backendId: 'backend-b1',
      state: 'online',
      kernelPool: true,
      kernelPoolReverse: true,
    ),
  )..capabilities = const {'kernelPool': true, 'kernelPoolReverse': true};

  final text = TextEditingController();
  addTearDown(text.dispose);

  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
      builder: (context, inner) => UiScale(
        touch: !desktop,
        child: TapThemeScope(brightness: Brightness.light, child: inner!),
      ),
      home: NewDraft(
        workspace: _DraftWorkspace(localSpace: localSpace, relaySpaces: [b1Space]),
        config: DraftConfig(),
        text: text,
        agent: 'claude',
        projectId: 'p1',
        waiting: 0,
        hello: '下午好',
        plugins: const [],
        onMenu: null,
        onCreated: (_) {},
        onMissing: (_) {},
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void _expectPoolGuideSections() {
  expect(find.byType(PoolGuidePage), findsOneWidget);
  expect(find.text('首次设置'), findsOneWidget);
  expect(find.text('日常步骤'), findsOneWidget);
  expect(find.text('分支'), findsOneWidget);
  expect(find.text('常见提示'), findsOneWidget);
}

void main() {
  setUp(clearDraftCaches);

  test('使用说明纯数据与实际展示内容一致，不含私有仓库链接或不存在的按钮名', () {
    expect(poolPageIntro, '项目保存在本机，由远程机器执行任务，改动再写回本机。');
    expect(poolExecutionHint, '任务在远程的副本中执行，完成后写回本机。');
    expect(poolQuickSteps.map((s) => s.title).toList(), ['选择「执行位置」', '核对文件并授权', '完成后「推送并写回本机」']);
    expect(poolDailySteps.map((s) => s.title).toList(), ['选分支', '发任务', '写回', '提交']);
    expect(poolCommonSidebarTips.map((t) => t.badge).toList(), ['未写回', '分支不同', '已暂停', '冲突']);
    expect(poolMoreGuideTips.any((t) => t.label == '未找到原 Git 仓库' && t.detail.contains('重建共享历史')), isTrue);
    final pausedTip = poolCommonSidebarTips.firstWhere((t) => t.badge == '已暂停');
    expect(pausedTip.detail.contains('.git'), isFalse);
    final allText = [
      poolPageIntro,
      poolExecutionHint,
      poolOverviewDiagramSemantics,
      poolDailyFlowDiagramSemantics,
      poolBranchesDiagramSemantics,
      for (final s in poolQuickSteps) '${s.title}\n${s.detail}\n${s.diagramSemantics}',
      for (final d in poolDailySteps) '${d.title}\n${d.machine}\n${d.detail}',
      for (final t in poolCommonSidebarTips) '${t.badge}\n${t.detail}',
      for (final t in poolMoreGuideTips) '${t.label}\n${t.detail}',
      ...poolSyncLimitNotes,
    ].join('\n');
    expect(allText.contains('切换到目标分支'), isFalse);
    expect(allText.contains('切换到 <分支名>'), isTrue);
    expect(allText.contains('http://'), isFalse);
    expect(allText.contains('https://'), isFalse);
    expect(allText.contains('github.com'), isFalse);
    expect(allText.contains('.md'), isFalse);
  });

  testWidgets('共享文件夹页：无共享且无副本时显示三步摘要，点击「使用说明」打开四段说明页（电脑与手机推入）', (tester) async {
    await _openPoolSettings(tester, desktop: true);
    expect(find.text(poolPageIntro), findsOneWidget);
    expect(find.text('1. 选择「执行位置」'), findsOneWidget);
    expect(find.text('2. 核对文件并授权'), findsOneWidget);
    expect(find.text('3. 完成后「推送并写回本机」'), findsOneWidget);

    await tester.tap(find.text('使用说明'));
    await tester.pumpAndSettle();
    _expectPoolGuideSections();
  });

  testWidgets('共享文件夹页（手机版）：点击「使用说明」由右侧 PageRoute 推入 PoolGuidePage', (tester) async {
    await _openPoolSettings(tester, desktop: false);
    expect(find.text('1. 选择「执行位置」'), findsOneWidget);

    await tester.tap(find.text('使用说明'));
    await tester.pumpAndSettle();
    _expectPoolGuideSections();
    final route = ModalRoute.of(tester.element(find.byType(PoolGuidePage)));
    expect(route, isA<PageRoute<dynamic>>());
  });

  testWidgets('共享文件夹页：已有共享或已有副本时不显示三步摘要，只保留「使用说明」入口', (tester) async {
    await _openPoolSettings(
      tester,
      shares: [
        {
          'id': 's1',
          'name': 'api-core',
          'path': '/srv/api-core',
          'state': 'active',
          'excludes': const <String>[],
          'useGitignore': true,
          'epoch': 1,
          'peers': const ['peer-b'],
          'createdAt': testNow - 60000,
          'updatedAt': testNow - 10000,
        },
      ],
    );
    expect(find.text(poolPageIntro), findsOneWidget);
    expect(find.text('使用说明'), findsOneWidget);
    expect(find.text('使用步骤'), findsNothing);
    expect(find.text('1. 选择「执行位置」'), findsNothing);
  });

  testWidgets('共享文件夹页：仅存在副本时同样不显示三步摘要', (tester) async {
    await _openPoolSettings(
      tester,
      replicas: [
        {
          'id': 'rep-1',
          'serverId': 'srv-a',
          'serverName': 'dev-mac',
          'folderId': 'f1',
          'name': 'web-client',
          'path': '/var/lib/tap-code/pool/replicas/rep-1',
          'state': 'ready',
          'createdAt': testNow - 60000,
          'clonedAt': testNow - 30000,
        },
      ],
    );
    expect(find.text(poolPageIntro), findsOneWidget);
    expect(find.text('使用说明'), findsOneWidget);
    expect(find.text('使用步骤'), findsNothing);
    expect(find.text('1. 选择「执行位置」'), findsNothing);
  });

  testWidgets('新会话「执行位置」选单：未授权任何远端时显示说明，底部「使用说明」打开同一个 PoolGuidePage', (tester) async {
    await _pumpDraftWithRemote(tester, desktop: true, authorized: false);

    await tester.tap(find.bySemanticsLabel('执行位置：本机'));
    await tester.pumpAndSettle();

    final hintFinder = find.text(poolExecutionHint);
    final headerFinder = find.text('远程执行内核');
    final authFinder = find.text('远程执行授权…');
    final guideFinder = find.text('使用说明');
    expect(hintFinder, findsOneWidget);
    expect(headerFinder, findsOneWidget);
    expect(guideFinder, findsOneWidget);
    expect(tester.getTopLeft(hintFinder).dy, lessThan(tester.getTopLeft(headerFinder).dy));
    expect(tester.getTopLeft(authFinder).dy, lessThan(tester.getTopLeft(guideFinder).dy));

    await tester.tap(guideFinder);
    await tester.pumpAndSettle();
    _expectPoolGuideSections();
  });

  testWidgets('新会话「执行位置」选单：已有已授权远端时不显示上方提示，手机点击「使用说明」由右侧 PageRoute 推入同一页', (tester) async {
    await _pumpDraftWithRemote(tester, desktop: false, authorized: true);

    await tester.tap(find.bySemanticsLabel('执行位置：本机'));
    await tester.pumpAndSettle();

    expect(find.text(poolExecutionHint), findsNothing);
    expect(find.text('使用说明'), findsOneWidget);

    await tester.tap(find.text('使用说明'));
    await tester.pumpAndSettle();
    _expectPoolGuideSections();
    final route = ModalRoute.of(tester.element(find.byType(PoolGuidePage)));
    expect(route, isA<PageRoute<dynamic>>());
  });

  testWidgets('说明页图文结构：窄宽 390 与放大字级 1.5x 不溢出、读屏说明完整、「更多」默认收起可展开', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.5)),
          child: UiScale(
            touch: true,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
        ),
        home: const PoolGuidePage(),
      ),
    );
    await tester.pumpAndSettle();

    // 窄寬 + 1.5x 放大字級：零溢出例外。
    expect(tester.takeException(), isNull);

    // 總覽圖、首次設定 3 張小圖、日常 4 步、分支對照圖均具單句讀屏說明。
    expect(find.bySemanticsLabel(poolOverviewDiagramSemantics), findsOneWidget);
    for (final step in poolQuickSteps) {
      expect(find.bySemanticsLabel(step.diagramSemantics), findsOneWidget);
    }
    expect(find.bySemanticsLabel(poolDailyFlowDiagramSemantics), findsOneWidget);
    expect(find.bySemanticsLabel(poolBranchesDiagramSemantics), findsOneWidget);

    // 4 個常見側欄記號直接顯示；「更多」預設收起，點擊後展開並顯示少見提示與大小限制，再點收起。
    expect(find.text('未写回'), findsOneWidget);
    expect(find.text('分支不同'), findsOneWidget);
    expect(find.text('已暂停'), findsOneWidget);
    expect(find.text('冲突'), findsOneWidget);
    expect(find.textContaining('未找到原 Git 仓库'), findsNothing);
    expect(find.textContaining('共享历史已重建'), findsNothing);
    expect(find.textContaining('100 MiB'), findsNothing);

    await tester.scrollUntilVisible(find.text('更多'), 250, scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('更多'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('未找到原 Git 仓库'), findsOneWidget);
    expect(find.textContaining('共享历史已重建'), findsOneWidget);
    expect(find.textContaining('100 MiB'), findsOneWidget);

    await tester.tap(find.text('更多'));
    await tester.pumpAndSettle();
    expect(find.textContaining('共享历史已重建'), findsNothing);
  });

  testWidgets('电脑版设置宽度下「日常步骤」四步横向排成一列且等高，「分支」两卡并排等高并标明本机／远程', (tester) async {
    await _openPoolSettings(tester, desktop: true);
    await tester.tap(find.text('使用说明'));
    await tester.pumpAndSettle();

    // 「日常步骤」四个标题的纵坐标相同（横排一列），且从左到右递增。
    final s1 = tester.getTopLeft(find.text('1. 选分支'));
    final s2 = tester.getTopLeft(find.text('2. 发任务'));
    final s3 = tester.getTopLeft(find.text('3. 写回'));
    final s4 = tester.getTopLeft(find.text('4. 提交'));
    expect((s1.dy - s4.dy).abs(), lessThan(2));
    expect(s1.dx, lessThan(s2.dx));
    expect(s2.dx, lessThan(s3.dx));
    expect(s3.dx, lessThan(s4.dx));

    // 「分支」两张卡片并排且标明本机／远程按钮前缀。
    final samePos = tester.getTopLeft(find.text('同一分支 · 可写回'));
    final diffPos = tester.getTopLeft(find.text('分支不同 · 不可写回'));
    expect((samePos.dy - diffPos.dy).abs(), lessThan(2));
    expect(samePos.dx, lessThan(diffPos.dx));
    expect(find.text('本机：'), findsOneWidget);
    expect(find.text('远程：'), findsOneWidget);
  });

  if (Platform.environment['EXPORT_GUIDE_IMAGES'] == '1') {
    testWidgets('导出 docs/images/shared-folders 浅色说明配图（每张 <= 200 KB）', (tester) async {
      final outDir = Directory('../docs/images/shared-folders');
      outDir.createSync(recursive: true);

      Future<void> exportDiagram(String name, Widget child, {double width = 660, double height = 560}) async {
        final key = GlobalKey();
        tester.view.physicalSize = Size(width * 2, height * 2);
        tester.view.devicePixelRatio = 2;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
            home: UiScale(
              touch: false,
              child: TapThemeScope(
                brightness: Brightness.light,
                child: Builder(
                  builder: (context) => ColoredBox(
                    color: TapTheme.colorsOf(context).bg,
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: RepaintBoundary(
                        key: key,
                        child: ColoredBox(
                          color: TapTheme.colorsOf(context).bg,
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: SizedBox(width: width - 32, child: child),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final bytes = await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2.0);
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          image.dispose();
          return data!.buffer.asUint8List();
        });
        expect(bytes, isNotNull);
        expect(bytes!.length, lessThanOrEqualTo(200 * 1024));
        File('${outDir.path}/$name.png').writeAsBytesSync(bytes);
      }

      await exportDiagram('overview', const PoolGuideOverviewDiagram());
      await exportDiagram('daily-flow', const PoolGuideDailyFlowDiagram());
      await exportDiagram('branches', const PoolGuideBranchesDiagram());
    });
  }
}
