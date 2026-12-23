// 會話欄剩下的幾項（pages/sidebar.dart、sidebar_notices.dart、worktree_sheets.dart 的 WorktreeBadge、ui/swipe_item.dart 的
// peek；對應 web/src/Sidebar.tsx、WorktreeSheets.tsx、SwipeItem.tsx、UpdateNotice.tsx、ParserNotice.tsx）：
// - 列標題後面的 worktree 標記：最寬是那一行的 40%，放不下時省略前面；正在看的那一列偏品牌色。
// - 第一次在手機上打開會話欄：最上面那一列往右露一下動作再回去（0.7 秒後開始、1.5 秒做完），記在這台、只露一次。
// - 底部的更新提示（各種狀態、下載、重新啟動的確認、只換前端的「应用」、沒成功的「查看」）與對話解析提示（點字打開那個
//   CLI、「忽略」記在這台、出現新的種類再提示）。
// - 選單的「恢复」：會話畫面開著時由它恢復（state/session_handles.dart），沒開著照原本的啟動參數。
// - 截圖跟網頁端量的 nav 情境（app/tool/spec/sidebar.mjs 的 WORKTREE=1、UPDATE=、PARSER=1）同一份資料。
import 'dart:convert';

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/update.dart' show ClientRelease;
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/pages/session/topbar.dart' show UpdateDot;
import 'package:tap_code/pages/sidebar_notices.dart';
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild;
import 'package:tap_code/pages/worktree_sheets.dart' show WorktreeBadge;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/session_handles.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show mix;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show phone;
import 'test_now.dart';

typedef Sent = ({String method, String path, Object? body});

int get _now => testNow;
int _ago(double minutes) => _now - (minutes * 60000).round();

/// 更新摘要（跟 sidebar.mjs 的 updateSummary 同一份）。
Map<String, Object?> summaryOf(String kind) {
  final latest = {
    'version': '0.4.2',
    'channel': 'stable',
    'size': 9437184,
    'newer': true,
    'restart': kind != 'refresh',
  };
  final base = {
    'available': true,
    'version': '0.4.1',
    'latest': latest,
    'download': {'state': 'idle'},
    'job': null,
  };
  return switch (kind) {
    'downloading' => {
      ...base,
      'download': {'state': 'running', 'version': '0.4.2', 'received': 4718592, 'total': 9437184},
    },
    'ready' || 'refresh' => {
      ...base,
      'download': {'state': 'ready', 'version': '0.4.2', 'restart': kind != 'refresh'},
    },
    // 一分半之前開始（照這一刻算：會話欄的時鐘照真的時間走）。
    'running' => {
      ...base,
      'job': {'kind': 'apply', 'running': true, 'startedAt': testNow - 90000, 'target': '0.4.2'},
    },
    'failed' => {
      ...base,
      'download': {'state': 'ready', 'version': '0.4.2', 'restart': true},
      'job': {'kind': 'apply', 'running': false, 'exit': 1, 'startedAt': _ago(20), 'finishedAt': _ago(18)},
    },
    'none' => {'available': false},
    _ => base,
  };
}

/// 原生客户端有新版本、執行內核已是最新的更新摘要：Release 上的 iOS、macOS、Android、Windows 版都是構建 431（後端 latest.clients 的樣子）。
Map<String, Object?> clientSummaryOf({int build = 431}) => {
  'available': true,
  'version': '0.4.2',
  'latest': {
    'version': '0.4.2',
    'channel': 'preview',
    'size': 9437184,
    'newer': false,
    'restart': false,
    'clients': {
      'ios': {
        'build': build,
        'name': 'Tap-Code-ios-unsigned.ipa',
        'size': 6291456,
        'url': 'https://github.com/example/tap-code/releases/download/preview/Tap-Code-ios-unsigned.ipa',
        'page': 'https://github.com/example/tap-code/releases/tag/preview',
      },
      'macos': {
        'build': build,
        'name': 'Tap-Code-pre-0.1.1-macos-unsigned.dmg',
        'size': 39845888,
        'url':
            'https://github.com/example/tap-code/releases/download/app-pre-0.1.1/Tap-Code-pre-0.1.1-macos-unsigned.dmg',
        'page': 'https://github.com/example/tap-code/releases/tag/app-pre-0.1.1',
      },
      'android': {
        'build': build,
        'name': 'Tap-Code-android-arm64.apk',
        'size': 74448896,
        'url': 'https://github.com/example/tap-code/releases/download/preview/Tap-Code-android-arm64.apk',
        'page': 'https://github.com/example/tap-code/releases/tag/preview',
      },
      'windows': {
        'build': build,
        'name': 'Tap-Code-windows-x64-unsigned.zip',
        'size': 28311552,
        'url': 'https://github.com/example/tap-code/releases/download/preview/Tap-Code-windows-x64-unsigned.zip',
        'page': 'https://github.com/example/tap-code/releases/tag/preview',
      },
    },
  },
  'download': {'state': 'idle'},
  'job': null,
};

/// 對話解析的摘要：Claude Code 有兩種未識別（sidebar.mjs 的 PARSER=1）。
List<Map<String, Object?>> briefsOf(List<String> claude) => [
  {
    'agent': 'claude',
    'version': 3,
    'at': _ago(30),
    'unknown': [
      for (final name in claude)
        {
          'name': name,
          'lines': 1,
          'versions': const ['2.1.330'],
        },
    ],
  },
  {'agent': 'codex', 'version': 2, 'at': _ago(30), 'unknown': const <Object>[]},
];

/// 不連後端的 API：更新摘要與對話解析照欄位回，下載、套用照 [onPost] 換摘要；記下送了什麼。
class _Api extends Api {
  _Api(this.sent) : super('http://fake', 't');

  final List<Sent> sent;
  Map<String, Object?> update = summaryOf('none');
  List<Map<String, Object?>> parsers = briefsOf(const []);
  void Function(String path)? onPost;
  ApiError? postFailure;

  Object? _answer(String method, String path) {
    if (path == '/info') return {'backendId': 'local'};
    if (path == '/system/update/summary') return update;
    if (path == '/parsers') return parsers;
    if (method == 'POST' && path == '/sessions') {
      return {
        'id': 'new-1',
        'projectId': 'p1',
        'agent': 'claude',
        'createdAt': _now,
        'status': 'running',
        'title': 'claude',
      };
    }
    if (path.startsWith('/history')) return {'items': const <Object>[]};
    if (path == '/projects' || path == '/sessions') return const <Object?>[];
    return const <String, Object?>{};
  }

  Future<T> _record<T>(String method, String path, Object? body) async {
    sent.add((method: method, path: path, body: body));
    if (method == 'POST') {
      if (postFailure case final failure?) throw failure;
      onPost?.call(path);
    }
    return jsonDecode(jsonEncode(_answer(method, path))) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _record<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) => _record<T>('POST', path, body);

  @override
  Future<T> put<T>(String path, [Object? body]) => _record<T>('PUT', path, body);

  @override
  Future<T> delete<T>(String path) => _record<T>('DELETE', path, null);
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _Api fake;

  @override
  Api get api => fake;

  @override
  Future<void> refresh() async {}

  @override
  Future<void> reloadProjects() async {}
}

Map<String, Object?> _worktree(String name) => {
  'name': name,
  'path': '/srv/web-app/.tap-code/worktrees/$name',
  'branch': 'tap/$name',
  'base': 'main',
  'baseCommit': 'abc1234',
};

Json _session(String id, [Map<String, Object?> extra = const {}]) => {
  'id': id,
  'projectId': 'p1',
  'title': 'claude',
  'agent': 'claude',
  'executable': 'claude',
  'createdAt': _ago(3),
  'status': 'running',
  'agentSessionId': 'conversation-$id',
  'cli': {'state': 'idle', 'since': _ago(3)},
  'activity': {'lastOutputAt': _ago(3)},
  ...extra,
};

/// nav 情境加上 WORKTREE=1：正在看的與在等你批准的各在自己的 worktree 裡（後者的名稱很長），另有一個已結束的。
List<Session> _sessions() => [
  for (final json in [
    _session('cur', {'topic': '跑一下测试，看看哪里有问题', 'worktree': _worktree('wt-1112-tests')}),
    _session('wait', {
      'topic': '把登录页的样式改一下',
      'createdAt': _ago(8),
      'worktree': _worktree('wt-1112-login-page-style-refresh'),
      'approval': {'id': 'ap-1', 'tool': 'Bash', 'summary': 'npm ci', 'at': _ago(1)},
      'cli': {'state': 'waiting', 'since': _ago(1)},
      'activity': {'lastOutputAt': _ago(1)},
    }),
    _session('ended', {'topic': '整理一下 README', 'createdAt': _ago(90), 'status': 'exited', 'exitCode': 0, 'cli': null}),
  ])
    Session.fromJson(json),
];

class _Workspace extends Workspace {
  _Workspace() : super(Servers(MemoryStore())) {
    local
      ..capabilities = {'batch': true, 'history': true, 'projectEdit': true}
      ..loaded = true
      ..link = Link.online
      ..projects = [const Project(id: 'p1', name: 'web-app', path: '/srv/web-app')]
      ..sessions = _sessions();
  }

  final sent = <Sent>[];
  late final api = _Api(sent);
  late final local = _Space(api);

  @override
  List<ServerSpace> get spaces => [local];

  @override
  List<ServerSpace> get relays => const [];

  @override
  List<ServerSpace> get directs => const [];
}

/// 結果：打開的「关于与更新」、對話解析的 CLI、換過去的新執行。
class _Outcome {
  var updates = 0;
  final parsers = <String>[];
  final launched = <String>[];
}

/// 手機：402×874 的畫面，左邊 340 寬的抽屜；電腦：1280×860、滑鼠操作，左邊 272 寬的會話欄。
Future<_Outcome> _show(
  WidgetTester tester,
  _Workspace workspace, {
  Brightness brightness = Brightness.light,
  bool desktop = false,
  Prefs? prefs,
  bool onScreen = true,
  bool notices = true,
  _Outcome? outcome,
}) async {
  final result = outcome ?? _Outcome();
  if (desktop) {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  } else {
    await phone(tester);
  }
  Widget sidebar() => Sidebar(
    workspace: workspace,
    activeId: 'cur',
    openIds: const {'cur'},
    onSelect: (_) {},
    onClose: () {},
    onNew: (_) {},
    onMissing: (_) {},
    onLaunched: (session) => result.launched.add(session.id),
    prefs: prefs,
    mobile: !desktop,
    onScreen: onScreen,
    onUpdates: notices ? () => result.updates++ : null,
    onParser: notices ? result.parsers.add : null,
  );
  Widget panel(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final width = desktop ? 272 * desktopPx : 340.0;
    return Align(
      alignment: Alignment.topLeft,
      child: RepaintBoundary(
        key: const ValueKey('sidebar'),
        child: SizedBox(
          width: width,
          child: Overlay(
            initialEntries: [
              OverlayEntry(
                builder: (context) => DecoratedBox(
                  decoration: BoxDecoration(
                    color: desktop ? c.sidebarBg : c.bg,
                    border: Border(right: BorderSide(color: desktop ? c.sidebarBorder : c.border)),
                  ),
                  child: sidebar(),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: !desktop,
        child: TapThemeScope(
          brightness: brightness,
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: testSans),
            child: child!,
          ),
        ),
      ),
      home: Builder(
        builder: (context) => ColoredBox(color: TapTheme.colorsOf(context).sessionBg, child: panel(context)),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  return result;
}

/// 收起會話欄（它的時鐘每秒走一次；提示的資料有人聽時才定時讀）。
Future<void> _close(WidgetTester tester) => tester.pumpWidget(const SizedBox());

Finder _label(String text) => find.bySemanticsLabel(text);

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await _settle(tester);
}

/// 觸控長按那一列（按住 600ms 再放開）。
Future<void> _hold(WidgetTester tester, Finder finder) async {
  final gesture = await tester.startGesture(tester.getCenter(finder), kind: PointerDeviceKind.touch);
  await tester.pump(const Duration(milliseconds: 600));
  await gesture.up();
  await _settle(tester);
}

/// 會話列標題的左緣（露一下時跟著往右移）。
double _titleLeft(WidgetTester tester, String title) => tester.getRect(find.text(title).first).left;

/// worktree 標記裡的字。
String _badgeText(WidgetTester tester, int index) =>
    tester.widget<Text>(find.descendant(of: find.byType(WorktreeBadge).at(index), matching: find.byType(Text))).data!;

void main() {
  setUp(SessionHandles.reset);

  group('worktree 標記', () {
    testWidgets('兩行排版置於第二行，有狀態時最寬 38%、放不下時省略前面；正在看的那一列偏品牌色，說明寫分支與 base', (tester) async {
      final workspace = _Workspace();
      await _show(tester, workspace, notices: false);
      // 正在看的那一列與在等你的那一列各一個 WorktreeBadge（不重複顯示）。
      expect(find.byType(WorktreeBadge), findsNWidgets(2));
      // 資料夾內依最後活躍時間降冪：在等你的那一列（1 分鐘前有輸出）排第 0 列，名稱很長、放不下時留著結尾，第二行有狀態時最寬 38%。
      final context = tester.element(find.byType(WorktreeBadge).at(0));
      final c = TapTheme.colorsOf(context);
      final long = _badgeText(tester, 0);
      expect(long.startsWith('…'), isTrue, reason: long);
      expect('wt-1112-login-page-style-refresh'.endsWith(long.substring(1)), isTrue, reason: long);
      expect(long.contains('refresh'), isTrue);
      final title = tester.getRect(find.text('把登录页的样式改一下'));
      final badge = tester.getRect(find.byType(WorktreeBadge).at(0));
      // 手機與桌面統一 Worktree 兩行排版，標記位於標題下方第二行右側。
      expect(badge.top, greaterThanOrEqualTo(title.bottom));
      final time = tester.getRect(find.text('1分钟').last);
      expect(badge.width, closeTo((time.right - title.left) * 0.38, 1.0));
      expect(badge.right, closeTo(time.right, 1.0));
      final other = tester.widget<Text>(
        find.descendant(of: find.byType(WorktreeBadge).at(0), matching: find.byType(Text)),
      );
      expect(other.style?.color, c.mutedFg);
      // 正在看的那一列（3 分鐘前有輸出）排第 1 列：名稱放得下，照原樣；顏色是品牌色 70% 混說明灰。
      final current = tester.widget<Text>(
        find.descendant(of: find.byType(WorktreeBadge).at(1), matching: find.byType(Text)),
      );
      expect(current.data, 'wt-1112-tests');
      expect(current.style?.color, mix(c.brand, 0.7, c.mutedFg));
      // 網頁端標記上的 title：放在那一列的無障礙說明裡，名稱照舊是標題。
      final semantics = tester.getSemantics(_label('跑一下测试，看看哪里有问题'));
      expect(semantics.hint, '在 worktree wt-1112-tests 里（分支 tap/wt-1112-tests，基于 main）');
      await _close(tester);
    });

    testWidgets('worktree 已經刪掉的不畫', (tester) async {
      final workspace = _Workspace();
      workspace.local.sessions = [
        Session.fromJson(
          _session('cur', {
            'topic': '跑一下测试，看看哪里有问题',
            'worktree': {..._worktree('wt-1112-tests'), 'removedAt': _ago(1)},
          }),
        ),
      ];
      await _show(tester, workspace, notices: false);
      expect(find.byType(WorktreeBadge), findsNothing);
      await _close(tester);
    });
  });

  group('第一次打開時往右露一下', () {
    testWidgets('打開 0.7 秒後最上面那一列往右露出 56 再回去，記在這台；之後不再露', (tester) async {
      final workspace = _Workspace();
      final prefs = Prefs.memory();
      // 抽屜收著：不露、不記。
      await _show(tester, workspace, prefs: prefs, onScreen: false, notices: false);
      final rest = _titleLeft(tester, '把登录页的样式改一下');
      final current = _titleLeft(tester, '跑一下测试，看看哪里有问题');
      await tester.pump(const Duration(seconds: 2));
      expect(prefs.swipeHinted, isFalse);
      expect(_titleLeft(tester, '把登录页的样式改一下'), rest);

      // 打開抽屜：0.7 秒後最上面那一列（在等你的）往右露出動作。Overlay 的 initialEntries 只在建立時放進去：先收掉。
      await _close(tester);
      await _show(tester, workspace, prefs: prefs, notices: false);
      await tester.pump(const Duration(milliseconds: 400));
      expect(_titleLeft(tester, '把登录页的样式改一下'), rest);
      await tester.pump(const Duration(milliseconds: 100));
      expect(prefs.swipeHinted, isTrue);
      await tester.pump();
      // 1.5 秒的 30%–60% 停在 56；動作露出來。
      await tester.pump(const Duration(milliseconds: 600));
      expect(_titleLeft(tester, '把登录页的样式改一下'), closeTo(rest + 56, 0.5));
      expect(_label('置顶'), findsWidgets);
      // 只有最上面那一列露（資料夾裡同一個會話也露，網頁端照會話 ID 比）；其他列不動。
      expect(_titleLeft(tester, '跑一下测试，看看哪里有问题'), current);
      await tester.pump(const Duration(milliseconds: 1000));
      expect(_titleLeft(tester, '把登录页的样式改一下'), rest);
      await tester.pump(const Duration(seconds: 2));

      // 再打開一次（記著示範過了）：不露。
      await _close(tester);
      await _show(tester, workspace, prefs: prefs, notices: false);
      await tester.pump(const Duration(milliseconds: 1500));
      expect(_titleLeft(tester, '把登录页的样式改一下'), rest);
      await _close(tester);
    });

    testWidgets('電腦上不能滑，不露', (tester) async {
      final workspace = _Workspace();
      final prefs = Prefs.memory();
      await _show(tester, workspace, prefs: prefs, desktop: true, notices: false);
      await tester.pump(const Duration(seconds: 3));
      expect(prefs.swipeHinted, isFalse);
      await _close(tester);
    });
  });

  group('底部的更新提示', () {
    testWidgets('有新版本：寫版本號，點字打開「客户端」；按「下载」先寫成下載中', (tester) async {
      final workspace = _Workspace();
      workspace.api.update = summaryOf('available');
      workspace.api.onPost = (path) {
        if (path == '/system/update/download') workspace.api.update = summaryOf('downloading');
      };
      final outcome = await _show(tester, workspace);
      expect(find.text('部署包 0.4.2 可更新'), findsOneWidget);
      await _tap(tester, _label('部署包 0.4.2 可更新'));
      expect(outcome.updates, 1);
      await _tap(tester, _label('下载'));
      expect(workspace.sent.where((sent) => sent.method == 'POST').map((sent) => sent.path), [
        '/system/update/download',
      ]);
      expect(find.text('正在下载部署包 0.4.2'), findsOneWidget);
      expect(find.text('50%'), findsOneWidget);
      // 下載時每秒讀一次。
      final reads = workspace.sent.where((sent) => sent.path == '/system/update/summary').length;
      await tester.pump(const Duration(seconds: 1));
      expect(workspace.sent.where((sent) => sent.path == '/system/update/summary').length, reads + 1);
      // 點這一行打開「关于与更新」。
      await _tap(tester, _label('正在下载部署包 0.4.2 50%'));
      expect(outcome.updates, 2);
      await _close(tester);
    });

    testWidgets('下載好了（後端有改）：按「重新启动」就地問一句，取消回去；確定後一直寫「正在更新」到做完', (tester) async {
      final workspace = _Workspace();
      workspace.api.update = summaryOf('ready');
      // 一個沒有保管程序拿著的會話：重啟時會結束。
      workspace.local.sessions = [
        ..._sessions(),
        Session.fromJson(_session('bare', {'topic': '旧的会话', 'restartEnds': true})),
      ];
      await _show(tester, workspace);
      expect(find.text('0.4.2 已下载'), findsOneWidget);
      await _tap(tester, _label('重新启动'));
      expect(find.text('执行内核将重启，1 个会话会结束'), findsOneWidget);
      await _tap(tester, _label('取消'));
      expect(find.text('0.4.2 已下载'), findsOneWidget);
      await _tap(tester, _label('重新启动'));
      // 按下就寫「正在更新…」；後端開始換版本、做完了（這台按的那一次）：照新的摘要寫（已是最新，不寫）。
      workspace.api.onPost = (path) => workspace.api.update = summaryOf('running');
      await _tap(tester, _label('重新启动').last);
      expect(workspace.sent.last.path, '/system/update/summary');
      expect(workspace.sent.where((sent) => sent.method == 'POST').single.path, '/system/update/apply');
      expect(find.text('正在更新…'), findsOneWidget);
      workspace.api.update = {
        'available': true,
        'version': '0.4.2',
        'latest': {'version': '0.4.2', 'size': 1, 'newer': false, 'restart': true},
        'download': {'state': 'idle'},
        'job': {'kind': 'apply', 'running': false, 'exit': 0, 'startedAt': _now, 'finishedAt': _now},
      };
      await tester.pump(const Duration(seconds: 2));
      await _settle(tester);
      expect(find.text('正在更新…'), findsNothing);
      expect(find.textContaining('0.4.2'), findsNothing);
      await _close(tester);
    });

    testWidgets('還由旧版托管应用代管：只換网页客户端也寫「重新启动」，問的那一句寫先遷移', (tester) async {
      final workspace = _Workspace();
      // 後端照代管算 restart（一定是 true）；這裡給 false，確認只看 migrate 也不會直接換。
      workspace.api.update = {...summaryOf('refresh'), 'migrate': true};
      await _show(tester, workspace);
      expect(_label('应用'), findsNothing);
      await _tap(tester, _label('重新启动'));
      expect(find.text('将先迁移到系统服务并移除旧版托管应用'), findsOneWidget);
      expect(workspace.sent.where((sent) => sent.method == 'POST'), isEmpty);
      await _tap(tester, _label('取消'));
      await _close(tester);
    });

    testWidgets('只換网页客户端：按鈕寫「应用」，按了直接換；沒開始成照實寫，「查看」打開「客户端」', (tester) async {
      final workspace = _Workspace();
      workspace.api.update = summaryOf('refresh');
      workspace.api.postFailure = const ApiError('已经有一次更新在进行', 409);
      final outcome = await _show(tester, workspace);
      expect(_label('应用'), findsOneWidget);
      await _tap(tester, _label('应用'));
      expect(workspace.sent.where((sent) => sent.method == 'POST').single.path, '/system/update/apply');
      expect(find.text('已经有一次更新在进行'), findsOneWidget);
      await _tap(tester, _label('查看'));
      expect(outcome.updates, 1);
      expect(find.text('0.4.2 已下载'), findsOneWidget);
      await _close(tester);
    });

    testWidgets('正在換版本寫用了多久；上一次沒成功寫原因；不是部署腳本裝的不寫', (tester) async {
      final workspace = _Workspace();
      workspace.api.update = summaryOf('running');
      await _show(tester, workspace);
      expect(find.text('正在更新…'), findsOneWidget);
      expect(find.text('1m 30s'), findsOneWidget);
      await _close(tester);

      final again = _Workspace()..api.update = summaryOf('failed');
      await _show(tester, again);
      expect(find.text('上一次更新没有成功'), findsOneWidget);
      expect(_label('查看'), findsOneWidget);
      await _close(tester);

      final none = _Workspace();
      await _show(tester, none);
      expect(find.textContaining('0.4'), findsNothing);
      await _close(tester);
    });
  });

  testWidgets('多條底部提示收斂為單槽優先佇列：預設只展最高優先一條（在「新会话」上方）並附 1/2 展開鈕，點開並列兩條', (tester) async {
    final workspace = _Workspace()..api.update = summaryOf('available');
    workspace.api.parsers = briefsOf(['pr-link', 'attachment']);
    await _show(tester, workspace);
    // 多條系統通知預設收斂為單槽（≤42px）展示最高優先的更新提示，右側附「1/2」展開膠囊。
    final update = tester.getRect(find.byType(UpdateNotice));
    expect(update.height, lessThanOrEqualTo(44));
    expect(update.bottom, lessThanOrEqualTo(tester.getRect(find.text('新会话')).top));
    expect(find.byType(ParserNotice), findsNothing);
    final download = tester.getRect(_label('下载'));
    expect(download.height, closeTo(30, 0.5));
    final expand = tester.getRect(_label('共 2 条通知，点击展开'));
    expect(find.text('1/2'), findsOneWidget);
    expect(expand.right, closeTo(update.right - 10, 0.5));
    expect(download.right, lessThan(expand.left));
    final main = tester.getRect(_label('部署包 0.4.2 可更新'));
    expect(main.left, 0);

    // 點擊「1/2」展開全部通知，再點「收起」恢復單槽。
    await _tap(tester, _label('共 2 条通知，点击展开'));
    final updateExpanded = tester.getRect(find.byType(UpdateNotice));
    final parser = tester.getRect(find.byType(ParserNotice));
    expect(parser.top, closeTo(updateExpanded.bottom, 0.5));
    expect(parser.height, lessThanOrEqualTo(44));
    final ignore = tester.getRect(_label('忽略'));
    expect(ignore.right, closeTo(parser.right - 10, 0.5));
    await _tap(tester, _label('收起通知列表'));
    expect(find.byType(ParserNotice), findsNothing);
    await _close(tester);
  });

  group('底部的對話解析提示', () {
    testWidgets('第一個有未識別種類的 CLI；點字打開它，「忽略」記在這台，出現新的種類再提示', (tester) async {
      final workspace = _Workspace();
      workspace.api.parsers = briefsOf(['pr-link', 'attachment']);
      final prefs = Prefs.memory();
      final outcome = await _show(tester, workspace, prefs: prefs);
      expect(find.text('Claude Code 的记录中有 2 种未识别'), findsOneWidget);
      await _tap(tester, _label('Claude Code 的记录中有 2 种未识别'));
      expect(outcome.parsers, ['claude']);
      await _tap(tester, _label('忽略'));
      expect(prefs.parserDismissed, ['claude:attachment|pr-link']);
      expect(find.textContaining('种未识别'), findsNothing);
      // 10 分鐘後再讀：多了一種，再提示。
      workspace.api.parsers = briefsOf(['pr-link', 'attachment', 'mode']);
      await tester.pump(const Duration(minutes: 10));
      await _settle(tester);
      expect(find.text('Claude Code 的记录中有 3 种未识别'), findsOneWidget);
      await _close(tester);
    });
  });

  group('截圖', () {
    for (final brightness in lightOnly) {
      testWidgets('手機：worktree 標記、有新版本與對話解析的提示（${brightness.name}）', (tester) async {
        final workspace = _Workspace();
        workspace.api.update = summaryOf('available');
        workspace.api.parsers = briefsOf(['pr-link', 'attachment']);
        await _show(tester, workspace, brightness: brightness);
        await expectLater(
          find.byKey(const ValueKey('sidebar')),
          matchesGoldenFile('goldens/sidebar_rest_${brightness.name}.png'),
        );
        await _close(tester);
      });
    }

    testWidgets('手機：重新啟動前問一句（light）', (tester) async {
      final workspace = _Workspace()..api.update = summaryOf('ready');
      workspace.api.parsers = briefsOf(['pr-link', 'attachment']);
      await _show(tester, workspace);
      await _tap(tester, _label('重新启动'));
      await expectLater(
        find.byKey(const ValueKey('sidebar')),
        matchesGoldenFile('goldens/sidebar_rest_asking_light.png'),
      );
      await _close(tester);
    });

    testWidgets('電腦：下載好了與對話解析的提示（light）', (tester) async {
      final workspace = _Workspace()..api.update = summaryOf('ready');
      workspace.api.parsers = briefsOf(['pr-link', 'attachment']);
      await _show(tester, workspace, desktop: true);
      await expectLater(
        find.byKey(const ValueKey('sidebar')),
        matchesGoldenFile('goldens/sidebar_rest_desktop_light.png'),
      );
      await _close(tester);
    });
  });

  // 原生版（iOS、macOS、Android、Windows）的客户端有新版本：設定鍵右上角一個小點（sidebar_notices.dart 的 SettingsUpdateHint），不另佔一行。
  group('原生客户端的新版本', () {
    void seedDirectClients() {
      final raw = (clientSummaryOf()['latest']! as Map<String, Object?>)['clients']! as Map<String, Object?>;
      final clients = <String, ClientRelease>{
        for (final entry in raw.entries) entry.key: ?ClientRelease.fromJson(entry.value, platform: entry.key),
      };
      for (final ch in ['stable', 'preview']) {
        DirectClientUpdater.debugSeedChannel(
          ch,
          DirectClientChannelSnapshot(channel: ch, checkedAt: testNow, clients: clients),
        );
      }
    }

    for (final desktop in [false, true]) {
      for (final brightness in lightOnly) {
        final name = '${desktop ? 'desktop' : 'phone'}_${brightness.name}';
        testWidgets('設定鍵上一個小點、名稱寫新版本，底部不多一行（$name）', (tester) async {
          DirectClientUpdater.debugReset();
          seedDirectClients();
          debugDefaultTargetPlatformOverride = desktop ? TargetPlatform.macOS : TargetPlatform.iOS;
          debugClientBuild = '430';
          addTearDown(() {
            DirectClientUpdater.debugReset();
            debugDefaultTargetPlatformOverride = null;
            debugClientBuild = null;
          });
          final workspace = _Workspace()..api.update = clientSummaryOf();
          await _show(tester, workspace, desktop: desktop, brightness: brightness);
          final settings = _label('设置（客户端有新版本 v431）');
          expect(settings, findsOneWidget);
          expect(_label('设置'), findsNothing);
          // 小點壓在齒輪圖示的右上角（在設定鍵裡面），跟選單鈕上的同一種。
          final dot = tester.getRect(find.byType(UpdateDot));
          final button = tester.getRect(settings);
          expect(button.contains(dot.topLeft) && button.contains(dot.bottomRight), isTrue, reason: '$dot in $button');
          expect(dot.width, closeTo(8, 0.01));
          expect(dot.height, closeTo(8, 0.01));
          // 執行內核已是最新：底部沒有更新那一行。
          expect(find.byType(NoticeMain), findsNothing);
          await expectLater(
            find.byKey(const ValueKey('sidebar')),
            matchesGoldenFile('goldens/sidebar_client_update_$name.png'),
          );
          await _close(tester);
        });
      }
    }

    testWidgets('Android 手機：設定鍵上一個小點、名稱寫新版本，跟 iPhone 一樣', (tester) async {
      DirectClientUpdater.debugReset();
      seedDirectClients();
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      debugClientBuild = '430';
      addTearDown(() {
        DirectClientUpdater.debugReset();
        debugDefaultTargetPlatformOverride = null;
        debugClientBuild = null;
      });
      final workspace = _Workspace()..api.update = clientSummaryOf();
      await _show(tester, workspace);
      final settings = _label('设置（客户端有新版本 v431）');
      expect(settings, findsOneWidget);
      final dot = tester.getRect(find.byType(UpdateDot));
      final button = tester.getRect(settings);
      expect(button.contains(dot.topLeft) && button.contains(dot.bottomRight), isTrue, reason: '$dot in $button');
      expect(find.byType(NoticeMain), findsNothing);
      await _close(tester);
    });

    testWidgets('Windows 電腦：設定鍵上一個小點、名稱寫新版本，跟 macOS 一樣', (tester) async {
      DirectClientUpdater.debugReset();
      seedDirectClients();
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      debugClientBuild = '430';
      addTearDown(() {
        DirectClientUpdater.debugReset();
        debugDefaultTargetPlatformOverride = null;
        debugClientBuild = null;
      });
      final workspace = _Workspace()..api.update = clientSummaryOf();
      await _show(tester, workspace, desktop: true);
      final settings = _label('设置（客户端有新版本 v431）');
      expect(settings, findsOneWidget);
      final dot = tester.getRect(find.byType(UpdateDot));
      final button = tester.getRect(settings);
      expect(button.contains(dot.topLeft) && button.contains(dot.bottomRight), isTrue, reason: '$dot in $button');
      expect(find.byType(NoticeMain), findsNothing);
      await _close(tester);
    });

    testWidgets('Release 上的不比這個 App 新、自己構建的、沒有發佈的平台：都不畫', (tester) async {
      DirectClientUpdater.debugReset();
      seedDirectClients();
      final workspace = _Workspace()..api.update = clientSummaryOf();
      addTearDown(() {
        DirectClientUpdater.debugReset();
        debugDefaultTargetPlatformOverride = null;
        debugClientBuild = null;
      });
      for (final (platform, own) in [
        (TargetPlatform.iOS, '431'),
        (TargetPlatform.iOS, ''),
        (TargetPlatform.android, '431'),
        (TargetPlatform.android, ''),
        (TargetPlatform.windows, '431'),
        (TargetPlatform.windows, '500'),
        (TargetPlatform.windows, ''),
        // Linux 沒有獨立發佈，跟網頁版一樣不提示。
        (TargetPlatform.linux, '1'),
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        debugClientBuild = own;
        await _show(tester, workspace);
        expect(_label('设置'), findsOneWidget, reason: '$platform $own');
        expect(find.byType(UpdateDot), findsNothing, reason: '$platform $own');
        await _close(tester);
      }
    });
  });

  group('恢复', () {
    testWidgets('會話畫面開著時由它恢復；沒開著照原本的啟動參數', (tester) async {
      final workspace = _Workspace();
      final outcome = await _show(tester, workspace, notices: false);
      var handled = 0;
      Future<void> restore() async => handled++;
      SessionHandles.register('ended', restore);
      await _tap(tester, _label('展开已结束的会话'));
      await _hold(tester, _label('整理一下 README'));
      await _tap(tester, find.bySemanticsLabel('恢复这段对话').last);
      expect(handled, 1);
      expect(workspace.sent.where((sent) => sent.method == 'POST'), isEmpty);

      SessionHandles.unregister('ended', restore);
      await _hold(tester, _label('整理一下 README'));
      await _tap(tester, find.bySemanticsLabel('恢复这段对话').last);
      final request = workspace.sent.lastWhere((sent) => sent.method == 'POST');
      expect(request.path, '/sessions');
      expect((request.body! as Map)['args'], ['--resume', 'conversation-ended']);
      expect(outcome.launched, ['new-1']);
      await _close(tester);
    });
  });
}
