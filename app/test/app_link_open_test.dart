// 點通知打開的 App 網址（tapcode://session/<會話>?server=<backendId>，lib/state/app_links.dart、pages/workspace.dart 的
// _followLink）：工作區照網址找出記住的那台伺服器，必要時換過去（照「切换服务器」同一套：工作區頁換成那台的），再打開那個
// 會話；冷啟動時點的那一則不先打開上次看的會話；蓋著的頁收起；找不到會話、伺服器，格式有誤時提示。工作區是假的：兩台記住的
// 伺服器各一份會話清單，切換照真的工作區先叫 beforeRootChange、記下選擇，外層照 main.dart 的寫法換掉工作區頁。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/app_link.dart';
import 'package:tap_code/logic/page_route.dart';
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/settings/pool_detail.dart';
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/state/app_links.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/session_requests.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';

const _a = Server(id: 'srv-a', name: '家里的 NAS', address: 'http://a', token: 'a-token');
const _b = Server(id: 'srv-b', name: 'Mac mini', address: 'http://b', token: 'b-token');

/// 兩台記住的伺服器各一份會話清單。只連目前選擇的那一台；切換照真的工作區先叫 beforeRootChange（工作區頁收起蓋著的頁）、
/// 記下選擇。構造時先給上層一份空的伺服器清單：真的工作區一建好就連目前的那台（網路）。
class _LinkWorkspace extends Workspace {
  _LinkWorkspace(this.saved, this.lists) : super(Servers(MemoryStore())) {
    _built = true;
  }

  final Servers saved;
  final Map<String, List<Session>> lists;
  var _built = false;

  /// 換過去的伺服器（照順序）。
  final switches = <String>[];

  /// 目前這台讀到清單了沒有（各台都讀到或確定連不上）。
  var listed = true;

  late final _spaces = {
    for (final MapEntry(:key, :value) in lists.entries)
      key: PagesSpace(PagesApi({}))
        ..projects = [
          Project.fromJson({'id': 'p1', 'name': 'web-app', 'path': '/srv/web-app'}),
        ]
        ..agents = [
          {'id': 'claude', 'name': 'Claude Code', 'available': true},
        ]
        ..info = BackendInfo.fromJson({
          'backendId': key,
          'capabilities': {'kernelPool': true},
        })
        ..sessions = value
        ..loaded = true,
  };

  @override
  Servers get servers => _built ? saved : super.servers;

  @override
  List<ServerSpace> get spaces => [?_spaces[saved.active?.id]];

  @override
  bool get settled => listed && !switching;

  @override
  List<Project> get projects => [for (final space in spaces) ...space.projects];

  @override
  Future<void> reloadServers() async {}

  @override
  Future<void> switchTo(String id, {Future<void> Function()? unmount}) async {
    if (switching || saved.active?.id == id) return;
    switches.add(id);
    changingRoot.value = true;
    notifyListeners();
    try {
      await (unmount ?? beforeRootChange)?.call();
      await saved.select(id);
    } finally {
      changingRoot.value = false;
      notifyListeners();
    }
  }
}

Session _session(String id, String topic) => pagesSession(id, {'topic': topic, 'agentSessionId': 'conversation-$id'});

/// 手機畫面；外層照 main.dart：切換中寫「正在切换服务器…」，工作區頁照目前的伺服器換一份。
Future<(_LinkWorkspace, Prefs)> _open(WidgetTester tester, {String? last, bool listed = true}) async {
  tester.view.physicalSize = const Size(402 * 3, 874 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  final servers = Servers(MemoryStore([_a, _b]));
  await servers.load();
  final workspace = _LinkWorkspace(servers, {
    _a.id: [_session('a1', '修复登录'), _session('a2', '整理样式')],
    _b.id: [_session('b2', '跑一遍测试'), _session('b9', '从 NAS 转来的会话')],
  })..listed = listed;
  final prefs = Prefs.memory();
  if (last != null) {
    prefs.useWorkspace(_a.id, migrate: true);
    prefs.lastSession = last;
  }
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: true,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: ListenableBuilder(
        listenable: Listenable.merge([servers, workspace.changingRoot]),
        builder: (context, _) => workspace.switching
            ? const Center(child: Text('正在切换服务器…'))
            : WorkspacePage(key: ValueKey(servers.active?.id), workspace: workspace, prefs: prefs),
      ),
    ),
  );
  await _settle(tester);
  return (workspace, prefs);
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

/// 眼前的會話（藏起來的不算）。
String? _shown(WidgetTester tester) {
  final screens = tester.widgetList<SessionScreen>(find.byType(SessionScreen)).where((screen) => screen.visible);
  return screens.isEmpty ? null : screens.single.session.id;
}

Future<void> _finish(WidgetTester tester, _LinkWorkspace workspace) async {
  await tester.pumpWidget(const SizedBox());
  // 會話串流連線的逾時（10 秒）與提示的計時走完。
  await tester.pump(const Duration(seconds: 11));
  workspace.dispose();
}

void main() {
  setUp(AppLinks.instance.reset);
  tearDown(AppLinks.instance.reset);

  testWidgets('冷啟動時點的通知：打開網址說的會話，不先打開上次看的', (tester) async {
    AppLinks.instance.receive('tapcode://session/a2?server=${_a.id}');
    final (workspace, prefs) = await _open(tester, last: 'a1');
    expect(_shown(tester), 'a2');
    expect(prefs.lastSession, 'a2');
    expect(workspace.switches, isEmpty);
    expect(AppLinks.instance.pending, isNull);
    await _finish(tester, workspace);
  });

  testWidgets('清單讀到之前等著，讀到了再打開；已開著時再點一則，蓋著的頁收起、換到那個會話', (tester) async {
    AppLinks.instance.receive('tapcode://session/a2?server=${_a.id}');
    final (workspace, prefs) = await _open(tester, last: 'a1', listed: false);
    // 還沒讀到清單，但目前的工作區已經有那個會話：直接打開。
    expect(_shown(tester), 'a2');
    // 已開著：設定這類的頁蓋在上面時點了通知。
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => const ColoredBox(color: Colors.white, child: Text('盖着的页')),
      ),
    );
    await _settle(tester);
    expect(find.text('盖着的页'), findsOneWidget);
    AppLinks.instance.receive('tapcode://session/a1?server=${_a.id}');
    await _settle(tester);
    expect(find.text('盖着的页'), findsNothing);
    expect(navigator.canPop(), isFalse);
    expect(_shown(tester), 'a1');
    expect(prefs.lastSession, 'a1');
    expect(workspace.switches, isEmpty);
    await _finish(tester, workspace);
  });

  testWidgets('會話在記住的另一台：照「切换服务器」換過去（先收起蓋著的頁），再打開那個會話', (tester) async {
    final (workspace, prefs) = await _open(tester, last: 'a1');
    expect(_shown(tester), 'a1');
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => const ColoredBox(color: Colors.white, child: Text('盖着的页')),
      ),
    );
    await _settle(tester);
    // 切換時外層換成「正在切换服务器…」：記下它出現過。
    var switching = false;
    void watch() => switching |= workspace.switching;
    workspace.changingRoot.addListener(watch);
    AppLinks.instance.receive('tapcode://session/b2?server=${_b.id}');
    await _settle(tester);
    workspace.changingRoot.removeListener(watch);
    expect(switching, isTrue);
    expect(workspace.switches, [_b.id]);
    expect(workspace.servers.active!.id, _b.id);
    // 切換前收起了蓋著的頁（工作區頁的 beforeRootChange），換好之後打開那個會話。
    expect(find.text('盖着的页'), findsNothing);
    expect(_shown(tester), 'b2');
    expect(prefs.lastSession, 'b2');
    expect(AppLinks.instance.pending, isNull);
    await _finish(tester, workspace);
  });

  testWidgets('從連上的其他伺服器轉來的：沒有記住發出通知的那台時，換到直接連接的會話所在的那台', (tester) async {
    final (workspace, _) = await _open(tester, last: 'a1');
    AppLinks.instance.receive('tapcode://session/b9?server=other-nas&origin=${_b.id}');
    await _settle(tester);
    expect(workspace.switches, [_b.id]);
    expect(_shown(tester), 'b9');
    await _finish(tester, workspace);
  });

  testWidgets('找不到會話、伺服器，網址格式有誤：提示，留在原本的會話', (tester) async {
    final (workspace, _) = await _open(tester, last: 'a1');
    AppLinks.instance.receive('tapcode://session/gone?server=${_a.id}');
    await _settle(tester);
    expect(find.text('无法打开该会话'), findsOneWidget);
    expect(find.text('未找到该会话，可能已删除。'), findsOneWidget);
    expect(_shown(tester), 'a1');
    await tester.tap(find.bySemanticsLabel('关闭提示'));
    await _settle(tester);

    AppLinks.instance.receive('tapcode://session/x1?server=unknown');
    await _settle(tester);
    expect(find.text('此设备未保存该会话所在的服务器。可在「设置 → 本设备 → 已保存的服务器」添加直接连接。'), findsOneWidget);
    expect(workspace.switches, isEmpty);
    expect(_shown(tester), 'a1');
    await tester.tap(find.bySemanticsLabel('关闭提示'));
    await _settle(tester);

    AppLinks.instance.receive('tapcode://open');
    await _settle(tester);
    expect(find.text('无法打开该链接'), findsOneWidget);
    expect(find.text('链接格式有误。'), findsOneWidget);
    expect(_shown(tester), 'a1');
    await _finish(tester, workspace);
  });

  testWidgets('網頁版的網址（打開頁面時的 `#/s/<會話>`、上一頁、點推送通知）：只在目前這台找，不換伺服器；找不到時提示', (tester) async {
    AppLinks.instance.openSession('a2');
    final (workspace, prefs) = await _open(tester, last: 'a1');
    expect(_shown(tester), 'a2');
    expect(prefs.lastSession, 'a2');
    // 點「这一轮完成了」的通知：換過去，要那個會話打開交付卡（會話畫面拿走了請求）。
    AppLinks.instance.openSession('a1', result: true);
    await _settle(tester);
    expect(_shown(tester), 'a1');
    expect(SessionRequests.instance.takePanel('a1'), isNull);
    // 另一台的會話（網址不帶伺服器）：不換過去，提示找不到。
    AppLinks.instance.openSession('b2');
    await _settle(tester);
    expect(workspace.switches, isEmpty);
    expect(find.text('未找到该会话，可能已删除。'), findsOneWidget);
    expect(_shown(tester), 'a1');
    await _finish(tester, workspace);
  });

  testWidgets('共享資料夾的通知：打開設定裡它的詳情；在記住的另一台時先換過去；找不到那台時提示', (tester) async {
    AppLinks.instance.receive('tapcode://pool/share/f1?server=${_a.id}');
    final (workspace, prefs) = await _open(tester, last: 'a1');
    await _settle(tester);
    // 冷啟動：詳情蓋在上面，底下照常打開上次看的會話。
    expect(tester.widget<PoolShareDetailPage>(find.byType(PoolShareDetailPage)).shareId, 'f1');
    // 有待處理的寫回衝突時，由詳情接著打開處理頁（這裡的詳情讀不到，還沒問過），而且只給一次。
    final take = tester.widget<PoolShareDetailPage>(find.byType(PoolShareDetailPage)).takeConflict!;
    expect([take(), take()], [true, false]);
    expect(prefs.lastSession, 'a1');
    expect(AppLinks.instance.pending, isNull);

    // 已開著時再點另一台的：先收起蓋著的頁、換過去，再打開。
    AppLinks.instance.receive('tapcode://pool/share/f2?server=other-nas&origin=${_b.id}');
    await _settle(tester);
    await _settle(tester);
    expect(workspace.switches, [_b.id]);
    expect(tester.widget<PoolShareDetailPage>(find.byType(PoolShareDetailPage)).shareId, 'f2');

    AppLinks.instance.receive('tapcode://pool/replica/r1?server=unknown');
    await _settle(tester);
    expect(find.text('无法打开该共享文件夹'), findsOneWidget);
    expect(workspace.switches, [_b.id]);
    await _finish(tester, workspace);
  });

  testWidgets('手機上已開著、沒有蓋著別的頁時點共享資料夾的通知：一樣直達詳情', (tester) async {
    final (workspace, _) = await _open(tester, last: 'a1');
    AppLinks.instance.open(AppLink.pool(PoolRoute('f1', server: _a.id)));
    // 一格開連結，一格推入三層頁面。
    await _settle(tester);
    await _settle(tester);
    expect(tester.widget<PoolShareDetailPage>(find.byType(PoolShareDetailPage)).shareId, 'f1');
    await _finish(tester, workspace);
  });

  testWidgets('換到那台還找不到：提示找不到會話，不換回原本的那台', (tester) async {
    final (workspace, _) = await _open(tester, last: 'a1');
    AppLinks.instance.receive('tapcode://session/gone?server=${_b.id}');
    await _settle(tester);
    expect(workspace.switches, [_b.id]);
    expect(find.text('未找到该会话，可能已删除。'), findsOneWidget);
    expect(AppLinks.instance.pending, isNull);
    await _finish(tester, workspace);
  });
}
