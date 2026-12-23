// 「添加项目」獨立分步頁完整元件測試與截圖基準。
// 覆蓋：
// - 三步完整流程、多伺服器切換與遠端新建資料夾（送到該台 API）、單台伺服器隱藏第一步。
// - 建立資料夾途中切換機器丟棄舊結果；保存途中鎖定機器切換並沿用原伺服器標籤。
// - 手機淺色／深色、電腦淺色與保存成功 4 張截圖基準（使用可注入時間 testNow 確保截圖不隨日期變動）。
// - 能力旗標晚到（browse 從無到 true）時自動載入目錄瀏覽區，不卡空白。
// - 新建資料夾輸入列開著時「保存项目」停用並提示「请先创建或取消新建文件夹」。
// - 點擊路徑列或編輯按鈕手打路徑與自動補全；先讀目錄成功才選中，不存在／檔案路徑維持原選擇並顯示錯誤；
//   支援 `~` 展開，相對路徑提示「请输入完整路径」。
// - 「最近在 CLI 里用过」先排除已添加的專案再取，不列已添加項目。
// - 手機（觸控）下進入下一層箭頭與麵包屑高度均不少於 40px。
// - 清單列、快捷入口、麵包屑與「上一级」皆包 FocusTap 可 Tab 聚焦並用 Enter 操作；外層 Focus 不多停焦點。
// - 手動修改名稱後選別的目錄不再覆蓋、清空後恢復跟隨；點擊「取消」不建專案並回 null；無 browse 降級手動模式可自動帶名與保存。
// - 底部固定列始終呈現「已选：…」（長路徑單行中間省略）；快捷入口每組最多顯示 3 項，其餘收合於「显示更多」。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/add_project_page.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show enabled;
import 'test_now.dart';

class _BrowseApi extends Api {
  _BrowseApi({
    required this.home,
    required this.tree,
    this.filePaths = const {},
    this.recent = const [],
    this.repos = const [],
  }) : super('http://fake');

  static const _userHome = '/home/me';
  final String home;
  final Set<String> filePaths;
  final Map<String, List<Map<String, Object?>>> tree;
  final List<Map<String, Object?>> recent;
  final List<Map<String, Object?>> repos;
  final requests = <(String method, String path, Object? body)>[];
  var _nextProject = 0;

  /// 若設定，呼叫 `POST /browse/mkdir` 時先等待此 Completer（用來測試建立途中切換機器）。
  Completer<void>? mkdirGate;

  /// 若設定，呼叫 `POST /projects` 時先等待此 Completer（用來測試保存途中切換機器）。
  Completer<void>? saveGate;

  /// 若設定，呼叫 `GET /fs/list?path=<key>` 時先等待對應 Completer（用來測試手打路徑讀取途中點選清單競態）。
  final listGates = <String, Completer<void>>{};

  Object? _handle(String method, String path, Object? body) {
    final uri = Uri.parse(path);
    switch ((method, uri.path)) {
      case ('GET', '/fs/suggest'):
        return {'home': home, 'recent': recent, 'repos': repos};
      case ('GET', '/fs/list'):
        var at = uri.queryParameters['path'] ?? '/';
        if (at == '~') {
          at = _userHome;
        } else if (at.startsWith('~/')) {
          at = '$_userHome/${at.substring(2)}';
        }
        final norm = at.length > 1 && at.endsWith('/') ? at.substring(0, at.length - 1) : at;
        if (filePaths.contains(norm)) {
          throw const ApiError('这不是文件夹', 400);
        }
        if (!tree.containsKey(norm)) {
          throw const ApiError('找不到这个文件夹', 404);
        }
        final parent = norm == '/'
            ? null
            : (norm.lastIndexOf('/') <= 0 ? '/' : norm.substring(0, norm.lastIndexOf('/')));
        return {'path': norm, 'parent': parent, 'entries': tree[norm]!};
      case ('POST', '/browse/mkdir'):
        final req = (body as Map).cast<String, dynamic>();
        final parent = req['parent'] as String;
        final name = req['name'] as String;
        final createdPath = parent == '/' ? '/$name' : '$parent/$name';
        final list = tree.putIfAbsent(parent, () => []);
        if (list.any((e) => e['name'] == name)) {
          throw const ApiError('已存在同名文件夹', 400);
        }
        list.add({'name': name, 'path': createdPath, 'git': false});
        tree.putIfAbsent(createdPath, () => []);
        return {'path': createdPath};
      case ('POST', '/projects'):
        final req = (body as Map).cast<String, dynamic>();
        return {'id': 'p-new-${++_nextProject}', 'name': req['name'], 'path': req['path']};
    }
    throw ApiError('未找到接口：$method $path', 404);
  }

  Future<T> _call<T>(String method, String path, Object? body) async {
    requests.add((method, path, body));
    final uri = Uri.parse(path);
    final uriPath = uri.path;
    if (method == 'GET' && uriPath == '/fs/list') {
      final gate = listGates[uri.queryParameters['path']];
      if (gate != null) await gate.future;
    }
    if (method == 'POST' && uriPath == '/browse/mkdir' && mkdirGate != null) {
      await mkdirGate!.future;
    }
    if (method == 'POST' && uriPath == '/projects' && saveGate != null) {
      await saveGate!.future;
    }
    return jsonDecode(jsonEncode(_handle(method, path, body))) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _call<T>('POST', path, body ?? const {});
}

class _FakeSpace extends ServerSpace {
  _FakeSpace(this.fake, {required String id, required String name})
    : super(Server(id: id, name: name, address: 'http://fake', token: 't'));

  final _BrowseApi fake;

  @override
  Api get api => fake;
}

class _FakeWorkspace extends Workspace {
  _FakeWorkspace(this._spaces) : super(Servers(MemoryStore()));

  final List<ServerSpace> _spaces;

  @override
  List<ServerSpace> get spaces => _spaces;

  @override
  List<Project> get projects => [for (final s in _spaces) ...s.projects];

  void emitChange() => notifyListeners();
}

_BrowseApi _localApi({bool extraShortcuts = false}) => _BrowseApi(
  home: '/home/me/code',
  filePaths: const {'/home/me/code/README.md'},
  recent: [
    {'path': '/home/me/code/web-app', 'name': 'web-app', 'source': 'claude', 'lastUsed': testNow - 60000},
    {'path': '/home/me/code/notes', 'name': 'notes', 'source': 'codex', 'lastUsed': testNow - 3600000},
    if (extraShortcuts) ...[
      {'path': '/home/me/code/cli-a', 'name': 'cli-a', 'source': 'claude', 'lastUsed': testNow - 7200000},
      {'path': '/home/me/code/cli-b', 'name': 'cli-b', 'source': 'claude', 'lastUsed': testNow - 10800000},
      {'path': '/home/me/code/cli-c', 'name': 'cli-c', 'source': 'codex', 'lastUsed': testNow - 14400000},
    ],
  ],
  repos: [
    {'name': 'api-server', 'path': '/home/me/code/api-server', 'git': true},
    if (extraShortcuts) ...[
      {'name': 'repo-2', 'path': '/home/me/code/repo-2', 'git': true},
      {'name': 'repo-3', 'path': '/home/me/code/repo-3', 'git': true},
      {'name': 'repo-4', 'path': '/home/me/code/repo-4', 'git': true},
    ],
  ],
  tree: {
    '/': [
      {'name': 'home', 'path': '/home', 'git': false},
      {'name': 'srv', 'path': '/srv', 'git': false},
    ],
    '/home': [
      {'name': 'me', 'path': '/home/me', 'git': false},
    ],
    '/home/me': [
      {'name': 'code', 'path': '/home/me/code', 'git': false},
      {'name': 'docs', 'path': '/home/me/docs', 'git': false},
    ],
    '/home/me/code': [
      {'name': 'web-app', 'path': '/home/me/code/web-app', 'git': true},
      {'name': 'api-server', 'path': '/home/me/code/api-server', 'git': true},
      {'name': 'notes', 'path': '/home/me/code/notes', 'git': false},
    ],
    '/home/me/code/web-app': [
      {'name': 'packages', 'path': '/home/me/code/web-app/packages', 'git': false},
    ],
    '/home/me/code/api-server': [],
    '/home/me/code/notes': [],
    '/home/me/docs': [],
    '/srv': [
      {'name': 'data', 'path': '/srv/data', 'git': false},
    ],
    '/srv/data': [],
  },
);

/// 持有分步頁關閉後的回傳結果（可變容器，避免回傳打開當下的舊值）。
class _PageSession {
  AddProjectOutcome? outcome;
  var closed = false;
}

Future<_PageSession> _pumpPage(
  WidgetTester tester,
  Workspace workspace, {
  bool mobile = false,
  Brightness brightness = Brightness.light,
  String? initialServer,
}) async {
  tester.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  final session = _PageSession();
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: mobile,
        child: TapThemeScope(brightness: brightness, child: child!),
      ),
      home: _AutoOpen(
        key: UniqueKey(),
        open: (context) async {
          session.outcome = await showAddProjectPage(
            context,
            workspace: workspace,
            initialServer: initialServer,
            now: () => testNow,
          );
          session.closed = true;
        },
      ),
    ),
  );
  await tester.pumpAndSettle();
  return session;
}

class _AutoOpen extends StatefulWidget {
  const _AutoOpen({super.key, required this.open});

  final Future<void> Function(BuildContext context) open;

  @override
  State<_AutoOpen> createState() => _AutoOpenState();
}

class _AutoOpenState extends State<_AutoOpen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.open(context));
  }

  @override
  Widget build(BuildContext context) => ColoredBox(color: TapTheme.colorsOf(context).sessionBg);
}

void main() {
  testWidgets('截圖基準：手機淺色／深色、電腦淺色與保存成功畫面', (tester) async {
    _FakeWorkspace makeWs() {
      final localSpace = _FakeSpace(_localApi(), id: 'local', name: '本机')
        ..capabilities = {'browse': true, 'browseCreate': true}
        ..projects = [const Project(id: 'p1', name: 'web-app', path: '/home/me/code/web-app')];
      final remoteSpace = _FakeSpace(
        _BrowseApi(home: '/srv/work', tree: const {'/srv/work': []}),
        id: 'build-01',
        name: 'build-01',
      )..capabilities = {'browse': true, 'browseCreate': true};
      return _FakeWorkspace([localSpace, remoteSpace]);
    }

    for (final brightness in lightOnly) {
      await _pumpPage(tester, makeWs(), mobile: true, brightness: brightness);
      await tester.tap(find.bySemanticsLabel('api-server').last);
      await tester.pumpAndSettle();
      await expectLater(
        find.byType(AddProjectPage),
        matchesGoldenFile('goldens/add_project_mobile_${brightness.name}.png'),
      );
    }

    await _pumpPage(tester, makeWs(), mobile: false, brightness: Brightness.light);
    await tester.tap(find.bySemanticsLabel('api-server').last);
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/add_project_desktop_light.png'));

    await tester.tap(find.bySemanticsLabel('保存项目'));
    await tester.pumpAndSettle();
    await expectLater(find.byType(AddProjectPage), matchesGoldenFile('goldens/add_project_saved_light.png'));
  });

  testWidgets('三步完整流程（多伺服器切換、麵包屑與上一级、已添加不可選、遠端新建資料夾與保存後開始會話）', (tester) async {
    final localApi = _localApi();
    final remoteApi = _BrowseApi(
      home: '/srv/work',
      tree: {
        '/': [
          {'name': 'srv', 'path': '/srv', 'git': false},
        ],
        '/srv': [
          {'name': 'work', 'path': '/srv/work', 'git': false},
        ],
        '/srv/work': [
          {'name': 'gpu-train', 'path': '/srv/work/gpu-train', 'git': true},
        ],
        '/srv/work/gpu-train': [],
      },
    );
    final localSpace = _FakeSpace(localApi, id: 'local', name: '本机')
      ..capabilities = {'browse': true, 'browseCreate': true}
      ..projects = [const Project(id: 'p1', name: 'web-app', path: '/home/me/code/web-app')];
    final remoteSpace = _FakeSpace(remoteApi, id: 'build-01', name: 'build-01')
      ..capabilities = {'browse': true, 'browseCreate': true};
    final ws = _FakeWorkspace([localSpace, remoteSpace]);

    final session = await _pumpPage(tester, ws, mobile: false);

    // 多台伺服器：出現步驟「所在的机器」「选择文件夹」「项目名称」。
    expect(find.text('所在的机器'), findsOneWidget);
    expect(find.text('选择文件夹'), findsOneWidget);
    expect(find.text('项目名称'), findsOneWidget);
    expect(find.text('尚未选择文件夹'), findsOneWidget);
    expect(enabled(tester, '保存项目'), isFalse);

    // 「最近在 CLI 里用过」先排除已添加的 web-app，只出現未添加的 notes。
    expect(find.bySemanticsLabel('notes'), findsNWidgets(2)); // 快捷入口 + 子目錄清單
    expect(find.bySemanticsLabel('web-app，已添加'), findsOneWidget); // 僅出現在子目錄清單

    // 1) 已加入的專案目錄（web-app）標註「已添加」且不可選中，點擊列或右側「进入 web-app」均可直接進入查看其子目錄。
    expect(find.bySemanticsLabel('进入 web-app'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('web-app，已添加'));
    await tester.pumpAndSettle();
    expect(find.text('尚未选择文件夹'), findsOneWidget);
    expect(find.text('packages'), findsOneWidget);
    expect(find.text('当前文件夹已添加'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('上一级'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('进入 web-app'));
    await tester.pumpAndSettle();
    expect(find.text('packages'), findsOneWidget);
    expect(find.text('当前文件夹已添加'), findsOneWidget);

    // 2) 點擊「上一级」回到 /home/me/code，再點麵包屑「me」回 /home/me。
    await tester.tap(find.bySemanticsLabel('上一级'));
    await tester.pumpAndSettle();
    expect(find.text('api-server'), findsWidgets);
    await tester.tap(find.bySemanticsLabel('返回 me'));
    await tester.pumpAndSettle();
    expect(find.text('docs'), findsOneWidget);

    // 3) 切換到遠端伺服器「build-01」，在遠端建立新資料夾並確認送到 remoteApi（而非 localApi）。
    await tester.tap(find.bySemanticsLabel('build-01'));
    await tester.pumpAndSettle();
    expect(find.text('gpu-train'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('新建文件夹'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, 'remote-exp');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('创建'));
    await tester.pumpAndSettle();
    expect(remoteApi.requests.where((r) => r.$1 == 'POST' && r.$2 == '/browse/mkdir').single.$3, {
      'parent': '/srv/work',
      'name': 'remote-exp',
    });
    expect(localApi.requests.where((r) => r.$1 == 'POST' && r.$2 == '/browse/mkdir'), isEmpty);
    expect(find.text('/srv/work/remote-exp'), findsOneWidget);

    // 4) 修改專案名稱並保存，確認送到遠端伺服器 API 並顯示「已添加」與「build-01」標籤。
    await tester.enterText(find.byType(EditableText).last, '训练仓库');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('保存项目'));
    await tester.pumpAndSettle();
    expect(remoteApi.requests.where((r) => r.$1 == 'POST' && r.$2 == '/projects').single.$3, {
      'name': '训练仓库',
      'path': '/srv/work/remote-exp',
    });
    expect(find.text('已添加'), findsOneWidget);
    expect(find.text('训练仓库'), findsOneWidget);
    expect(find.text('build-01'), findsOneWidget);

    // 5) 點擊「在此项目开始会话」回傳 startSession: true。
    await tester.tap(find.bySemanticsLabel('在此项目开始会话'));
    await tester.pumpAndSettle();
    expect(session.closed, isTrue);
    expect(session.outcome, isNotNull);
    expect(session.outcome!.project.name, '训练仓库');
    expect(session.outcome!.project.path, '/srv/work/remote-exp');
    expect(session.outcome!.startSession, isTrue);
  });

  testWidgets('建立資料夾途中切換機器，舊機器的回應直接丟棄不串台', (tester) async {
    final gate = Completer<void>();
    final localApi = _localApi()..mkdirGate = gate;
    final remoteApi = _BrowseApi(
      home: '/srv/work',
      tree: {
        '/': [
          {'name': 'srv', 'path': '/srv', 'git': false},
        ],
        '/srv': [
          {'name': 'work', 'path': '/srv/work', 'git': false},
        ],
        '/srv/work': [
          {'name': 'gpu-train', 'path': '/srv/work/gpu-train', 'git': true},
        ],
      },
    );
    final localSpace = _FakeSpace(localApi, id: 'local', name: '本机')
      ..capabilities = {'browse': true, 'browseCreate': true};
    final remoteSpace = _FakeSpace(remoteApi, id: 'build-01', name: 'build-01')
      ..capabilities = {'browse': true, 'browseCreate': true};

    await _pumpPage(tester, _FakeWorkspace([localSpace, remoteSpace]), mobile: false);

    // 在「本机」打開新建資料夾輸入「pending-dir」並按下「创建」（請求被 gate 卡住）。
    await tester.tap(find.bySemanticsLabel('新建文件夹'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, 'pending-dir');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('创建'));
    await tester.pump();

    // 請求尚未回來時切換至「build-01」。
    await tester.tap(find.bySemanticsLabel('build-01'));
    await tester.pumpAndSettle();
    expect(find.text('gpu-train'), findsOneWidget);
    expect(find.text('尚未选择文件夹'), findsOneWidget);

    // 放行舊機器的 mkdir 回應：新機器的「已选」仍為「尚未选择文件夹」，不被本機路徑污染。
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('尚未选择文件夹'), findsOneWidget);
    expect(find.textContaining('pending-dir'), findsNothing);
    expect(find.text('gpu-train'), findsOneWidget);
  });

  testWidgets('S1：能力旗標 browse 晚到時，自動載入目錄瀏覽區不卡空白', (tester) async {
    final api = _localApi();
    final space = _FakeSpace(api, id: 'local', name: '本机')..capabilities = const {};
    final ws = _FakeWorkspace([space]);

    await _pumpPage(tester, ws, mobile: false);
    // 初始尚未收到 capabilities.browse，顯示降級手動路徑輸入框。
    expect(find.text('执行主机上的文件夹'), findsOneWidget);

    // 模擬 /info 回來，能力旗標補上 browse 與 browseCreate。
    space.capabilities = {'browse': true, 'browseCreate': true};
    ws.emitChange();
    await tester.pumpAndSettle();

    // 自動初始化家目錄並列出子資料夾。
    expect(find.text('api-server'), findsWidgets);
    expect(find.text('新建文件夹'), findsOneWidget);
  });

  testWidgets('S2 與新建文件夹錯誤：輸入列開著時停用「保存项目」並提示，建好後自動選中', (tester) async {
    final api = _localApi();
    final space = _FakeSpace(api, id: 'local', name: '本机')
      ..capabilities = {'browse': true, 'browseCreate': true}
      ..projects = [const Project(id: 'p1', name: 'web-app', path: '/home/me/code/web-app')];

    final session = await _pumpPage(tester, _FakeWorkspace([space]), mobile: true);

    // 單台伺服器隱藏第一步。
    expect(find.text('所在的机器'), findsNothing);

    // 先選 api-server，此時「保存项目」可按。
    await tester.tap(find.bySemanticsLabel('api-server').last);
    await tester.pumpAndSettle();
    expect(enabled(tester, '保存项目'), isTrue);

    // 展開「新建文件夹」輸入列：「保存项目」立即停用，並顯示提示。
    await tester.tap(find.bySemanticsLabel('新建文件夹'));
    await tester.pumpAndSettle();
    expect(enabled(tester, '保存项目'), isFalse);
    expect(find.text('请先创建或取消新建文件夹'), findsOneWidget);

    // 空名稱與同名衝突就地顯示錯誤。
    await tester.tap(find.bySemanticsLabel('创建'));
    await tester.pump();
    expect(find.text('请输入名称'), findsOneWidget);

    await tester.enterText(find.byType(EditableText).first, 'notes');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('创建'));
    await tester.pumpAndSettle();
    expect(find.text('已存在同名文件夹'), findsOneWidget);

    // 改新名稱建立成功：收起輸入列、自動選中 fresh-app，且「保存项目」恢復可按。
    await tester.enterText(find.byType(EditableText).first, 'fresh-app');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('创建'));
    await tester.pumpAndSettle();
    expect(find.text('/home/me/code/fresh-app'), findsOneWidget);
    expect(enabled(tester, '保存项目'), isTrue);

    await tester.tap(find.bySemanticsLabel('保存项目'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('完成'));
    await tester.pumpAndSettle();
    expect(session.outcome!.project.path, '/home/me/code/fresh-app');
    expect(session.outcome!.startSession, isFalse);
  });

  testWidgets('S3：點擊路徑列手打路徑、停手 0.18 秒自動補全、Enter 跳至該目錄並選中', (tester) async {
    final api = _localApi();
    final space = _FakeSpace(api, id: 'local', name: '本机')..capabilities = {'browse': true, 'browseCreate': true};

    await _pumpPage(tester, _FakeWorkspace([space]), mobile: false);

    // 點「输入路径」切換為路徑輸入框。
    await tester.tap(find.bySemanticsLabel('输入路径'));
    await tester.pumpAndSettle();

    // 輸入 `/srv/d`，停手 0.2 秒後出現補全清單 `/srv/data`。
    await tester.enterText(find.byType(EditableText).first, '/srv/d');
    await tester.pump(const Duration(milliseconds: 220));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('/srv/data'), findsOneWidget);

    // 點選補全項：收起輸入框、跳到 /srv/data 並自動選中、專案名稱帶入 data。
    await tester.tap(find.bySemanticsLabel('/srv/data'));
    await tester.pumpAndSettle();
    expect(find.text('/srv/data'), findsOneWidget);
    expect(tester.widget<EditableText>(find.byType(EditableText).last).controller.text, 'data');

    // 再點目前麵包屑「data」進手打模式，直接鍵入 `/home/me/docs` 按 Enter 跳過去並選中。
    await tester.tap(find.bySemanticsLabel('当前文件夹 data，点击输入路径'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, '/home/me/docs');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('/home/me/docs'), findsOneWidget);
    expect(tester.widget<EditableText>(find.byType(EditableText).last).controller.text, 'docs');
  });

  testWidgets('R1 與 Q2：手打不存在或檔案路徑不選中並提示錯誤；相對路徑提示完整路徑；~ 路徑由後端展開後選中', (tester) async {
    final api = _localApi();
    final space = _FakeSpace(api, id: 'local', name: '本机')..capabilities = {'browse': true, 'browseCreate': true};

    await _pumpPage(tester, _FakeWorkspace([space]), mobile: false);

    // 1) 未選任何目錄時手打不存在路徑 `/srv/not-found` 按 Enter：顯示錯誤，維持「尚未选择文件夹」與停用保存鈕。
    await tester.tap(find.bySemanticsLabel('输入路径'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, '/srv/not-found');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('找不到这个文件夹'), findsOneWidget);
    expect(find.text('尚未选择文件夹'), findsOneWidget);
    expect(enabled(tester, '保存项目'), isFalse);

    // 2) 相對路徑 `docs/sub` 按 Enter：就地提示「请输入完整路径」，不收起輸入框也不改變選擇。
    await tester.enterText(find.byType(EditableText).first, 'docs/sub');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('请输入完整路径'), findsOneWidget);
    expect(find.text('尚未选择文件夹'), findsOneWidget);
    expect(enabled(tester, '保存项目'), isFalse);

    // 3) 關閉輸入框、先選中 api-server，再手打指向檔案的路徑 `/home/me/code/README.md`：顯示「这不是文件夹」，維持原選中 api-server。
    await tester.tap(find.bySemanticsLabel('取消输入路径'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('api-server').last);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('已选：/home/me/code/api-server'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('输入路径'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, '/home/me/code/README.md');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('这不是文件夹'), findsOneWidget);
    expect(find.bySemanticsLabel('已选：/home/me/code/api-server'), findsOneWidget);

    // 4) Q2：輸入 `~/docs` 按 Enter 交由後端展開回傳 `/home/me/docs`，成功收起輸入框並以回傳路徑選中。
    await tester.enterText(find.byType(EditableText).first, '~/docs');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('/home/me/docs'), findsOneWidget);
    expect(tester.widget<EditableText>(find.byType(EditableText).last).controller.text, 'docs');
    expect(enabled(tester, '保存项目'), isTrue);
  });

  testWidgets('W1：手打路徑讀取途中點下方清單列或上一级，舊手打請求回應回來時丟棄不覆蓋較新操作', (tester) async {
    // 1) 手打 `/srv/data` 卡在 gate，期間點下方清單選中 `notes`：放行後維持選中 `notes`。
    final selectGate = Completer<void>();
    final api1 = _localApi()..listGates['/srv/data'] = selectGate;
    final space1 = _FakeSpace(api1, id: 'local', name: '本机')..capabilities = {'browse': true, 'browseCreate': true};

    await _pumpPage(tester, _FakeWorkspace([space1]), mobile: false);
    await tester.tap(find.bySemanticsLabel('输入路径'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, '/srv/data');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    await tester.tap(find.bySemanticsLabel('notes').last);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('已选：/home/me/code/notes'), findsOneWidget);

    selectGate.complete();
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('已选：/home/me/code/notes'), findsOneWidget);
    expect(tester.widget<EditableText>(find.byType(EditableText).last).controller.text, 'notes');

    // 2) 手打 `/srv/data` 卡在 gate，期間點「上一级」切回 `/home/me`：放行後瀏覽區仍留 `/home/me`（看得到 `docs`）且未選中。
    final navGate = Completer<void>();
    final api2 = _localApi()..listGates['/srv/data'] = navGate;
    final space2 = _FakeSpace(api2, id: 'local', name: '本机')..capabilities = {'browse': true, 'browseCreate': true};

    await _pumpPage(tester, _FakeWorkspace([space2]), mobile: false);
    await tester.tap(find.bySemanticsLabel('输入路径'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, '/srv/data');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    await tester.tap(find.bySemanticsLabel('上一级'));
    await tester.pumpAndSettle();
    expect(find.text('docs'), findsOneWidget);

    navGate.complete();
    await tester.pumpAndSettle();
    expect(find.text('docs'), findsOneWidget);
    expect(find.text('尚未选择文件夹'), findsOneWidget);
  });

  testWidgets('Q1：保存途中鎖住機器切換，放行後以原目標伺服器完成並標示原機器名稱', (tester) async {
    final saveGate = Completer<void>();
    final localApi = _localApi()..saveGate = saveGate;
    final remoteApi = _BrowseApi(
      home: '/srv/work',
      tree: const {
        '/srv/work': [
          {'name': 'gpu-train', 'path': '/srv/work/gpu-train', 'git': true},
        ],
      },
    );
    final localSpace = _FakeSpace(localApi, id: 'local', name: '本机')
      ..capabilities = {'browse': true, 'browseCreate': true};
    final remoteSpace = _FakeSpace(remoteApi, id: 'build-01', name: 'build-01')
      ..capabilities = {'browse': true, 'browseCreate': true};

    await _pumpPage(tester, _FakeWorkspace([localSpace, remoteSpace]), mobile: false);

    // 在本机選中 api-server 並點擊保存（卡在 saveGate）。
    await tester.tap(find.bySemanticsLabel('api-server').last);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('保存项目'));
    await tester.pump();
    expect(find.text('正在保存…'), findsOneWidget);

    // 保存途中嘗試點擊「build-01」切換機器：被 AbsorbPointer 與 _saving 擋住，不會切到遠端。
    await tester.tap(find.bySemanticsLabel('build-01'), warnIfMissed: false);
    await tester.pump();
    expect(find.text('gpu-train'), findsNothing);

    // 放行保存：完成頁顯示專案與原目標伺服器「本机」，遠端未收到保存請求。
    saveGate.complete();
    await tester.pumpAndSettle();
    expect(find.text('已添加'), findsOneWidget);
    expect(find.text('本机'), findsOneWidget);
    expect(localApi.requests.where((r) => r.$1 == 'POST' && r.$2 == '/projects'), hasLength(1));
    expect(remoteApi.requests.where((r) => r.$1 == 'POST' && r.$2 == '/projects'), isEmpty);
  });

  testWidgets('S5 與 S6：手機觸控目標不少於 40px；鍵盤 Tab／Enter 可操作清單與麵包屑', (tester) async {
    final space = _FakeSpace(_localApi(), id: 'local', name: '本机')
      ..capabilities = {'browse': true, 'browseCreate': true};

    // 手機觸控尺寸檢查。
    await _pumpPage(tester, _FakeWorkspace([space]), mobile: true);
    final enterArrow = tester.getRect(find.bySemanticsLabel('进入 api-server'));
    expect(enterArrow.width, greaterThanOrEqualTo(40));
    expect(enterArrow.height, greaterThanOrEqualTo(40));
    final crumbMe = tester.getRect(find.bySemanticsLabel('返回 me'));
    expect(crumbMe.height, greaterThanOrEqualTo(40));

    // 桌面鍵盤聚焦與 Tab／Enter 操作：從「选择当前文件夹」一路 Tab 到「上一级」並按 Enter 返回上層。
    await _pumpPage(tester, _FakeWorkspace([space]), mobile: false);
    final chooseCurrent = Focus.of(tester.element(find.bySemanticsLabel('选择当前文件夹')));
    chooseCurrent.requestFocus();
    await tester.pump();
    final upNode = Focus.of(tester.element(find.text('上一级')));
    for (var i = 0; i < 6 && !upNode.hasFocus; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(upNode.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('docs'), findsOneWidget);
  });

  testWidgets('S8 與 S10：手改名稱不再被覆蓋、清空恢復帶入、取消回 null、快捷入口每組最多 3 項與「显示更多」', (tester) async {
    final api = _localApi(extraShortcuts: true);
    final space = _FakeSpace(api, id: 'local', name: '本机')
      ..capabilities = {'browse': true, 'browseCreate': true}
      ..projects = [const Project(id: 'p1', name: 'web-app', path: '/home/me/code/web-app')];

    final session = await _pumpPage(tester, _FakeWorkspace([space]), mobile: false);

    // 最近用過（排除 web-app 後有 4 筆）預設只顯示 3 筆，cli-c 收在「显示更多」；點後展開。
    expect(find.text('cli-b'), findsOneWidget);
    expect(find.text('cli-c'), findsNothing);
    await tester.tap(find.bySemanticsLabel('显示更多最近在 CLI 里用过（共 4 项）'));
    await tester.pumpAndSettle();
    expect(find.text('cli-c'), findsOneWidget);

    // Git 仓库有 4 筆，預設只顯示 3 筆，repo-4 收在「显示更多」。
    expect(find.text('repo-3'), findsOneWidget);
    expect(find.text('repo-4'), findsNothing);
    await tester.tap(find.bySemanticsLabel('显示更多Git 仓库（共 4 项）'));
    await tester.pumpAndSettle();
    expect(find.text('repo-4'), findsOneWidget);

    // 選 api-server 自動帶名；手動改名後選 notes 不再覆蓋；清空名稱後再選 api-server 恢復自動帶入。
    await tester.ensureVisible(find.bySemanticsLabel('api-server').last);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('api-server').last);
    await tester.pump();
    final nameField = find.byType(EditableText).last;
    expect(tester.widget<EditableText>(nameField).controller.text, 'api-server');

    await tester.ensureVisible(nameField);
    await tester.pumpAndSettle();
    await tester.enterText(nameField, '我的自订名称');
    await tester.pump();
    await tester.ensureVisible(find.bySemanticsLabel('notes').last);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('notes').last);
    await tester.pump();
    expect(tester.widget<EditableText>(nameField).controller.text, '我的自订名称');

    await tester.ensureVisible(nameField);
    await tester.pumpAndSettle();
    await tester.enterText(nameField, '');
    await tester.pump();
    await tester.ensureVisible(find.bySemanticsLabel('api-server').last);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('api-server').last);
    await tester.pump();
    expect(tester.widget<EditableText>(nameField).controller.text, 'api-server');

    // 點擊「取消」關閉分步頁，不建立專案並回傳 null。
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pumpAndSettle();
    expect(session.closed, isTrue);
    expect(session.outcome, isNull);
    expect(api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/projects'), isEmpty);
  });

  testWidgets('沒有 browseCreate 不顯示新建按鈕；沒有 browse 降級手動模式可帶名與保存', (tester) async {
    // 1) 有 browse 但沒有 browseCreate：不顯示「新建文件夹」，其餘瀏覽照常。
    final noCreateSpace = _FakeSpace(_localApi(), id: 'local', name: '本机')..capabilities = {'browse': true};
    await _pumpPage(tester, _FakeWorkspace([noCreateSpace]));
    expect(find.text('新建文件夹'), findsNothing);
    expect(find.text('选择当前文件夹'), findsOneWidget);

    // 2) 舊後端沒有 browse：降級顯示手動輸入路徑，打字自動帶入名稱並送出正確 POST /projects。
    final manualApi = _localApi();
    final noBrowseSpace = _FakeSpace(manualApi, id: 'local', name: '本机')..capabilities = const {};
    await _pumpPage(tester, _FakeWorkspace([noBrowseSpace]));
    expect(find.text('新建文件夹'), findsNothing);
    expect(find.text('执行主机上的文件夹'), findsOneWidget);

    await tester.enterText(find.byType(EditableText).first, '/srv/manual-proj');
    await tester.pump();
    expect(tester.widget<EditableText>(find.byType(EditableText).last).controller.text, 'manual-proj');
    await tester.tap(find.bySemanticsLabel('保存项目'));
    await tester.pumpAndSettle();
    expect(manualApi.requests.where((r) => r.$1 == 'POST' && r.$2 == '/projects').single.$3, {
      'name': 'manual-proj',
      'path': '/srv/manual-proj',
    });
  });
}
