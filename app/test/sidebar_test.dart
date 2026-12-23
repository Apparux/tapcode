// 會話欄的「选择多个」與其他伺服器的分組（pages/sidebar.dart、selection_bar.dart，對應 web/src/Sidebar.tsx、
// SelectionBar.tsx）：
// - 按「选择多个会话」進入選擇：每列換成勾選框、資料夾標題可以整個選，底部換成動作列；「取消」「完成选择」離開。
// - 點幾列、整個資料夾、全選；動作列照選的會話列出置頂、恢復、隱藏、結束、刪除，危險的先確認（0.6 秒內按不下）。
// - 批次的請求照會話所在的伺服器分開送（本機的送本機、其他伺服器的送那台的那一份）；部分失敗時只留沒做成的。
// - 其他伺服器各成一組：標題寫連線狀態與在等你的數量，連不上、登入失效、斷開時寫原因；「⋯」斷開或連接。
// - 底部列：手機的设置、用量统计一格 --hit（31.6 見方），電腦的主機名稱後面接「·」、連線狀態靠右。
// - 截圖：手機 340 寬的抽屜（淺色、深色），電腦 272 寬（淺色）。
import 'dart:convert';

import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/servers.dart';
import 'package:tap_code/pages/selection_bar.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/glyph.dart' show LinkDot;
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show phone;
import 'press_test.dart' show fillOf, glyphOf, pressOn;
import 'test_now.dart';

/// 一則請求：哪一台、路徑、內容。
typedef Sent = ({String server, String path, Object? body});

/// 不連後端的 API：記下送了什麼；批次處理照 [failing] 回失敗的那幾個。
class _Api extends Api {
  _Api(this.name, this.sent) : super('http://fake', 't');

  final String name;
  final List<Sent> sent;

  /// 批次處理時回「沒做成」的會話與原因。
  final failing = <String, String>{};

  Object? _answer(String path, Object? body) {
    if (path != '/sessions/batch') return null;
    final ids = [for (final id in (body! as Map)['ids'] as List) id as String];
    return {
      'done': [
        for (final id in ids)
          if (!failing.containsKey(id)) id,
      ],
      'failed': [
        for (final id in ids)
          if (failing.containsKey(id)) {'id': id, 'error': failing[id]},
      ],
    };
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    sent.add((server: name, path: path, body: body));
    return jsonDecode(jsonEncode(_answer(path, body))) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => throw const ApiError('没有这个接口', 404);
}

class _Space extends ServerSpace {
  _Space(String id, String name, this.fake, {super.relay, String address = 'http://fake'})
    : super(Server(id: id, name: name, address: address, token: 't'));

  final _Api fake;

  @override
  Api get api => fake;
}

// 全檔截圖可能跑超過一分鐘，建立情境時重新取時，避免相對時間隨前面測試的耗時漂移。
int get _now => testNow;

Session _session(String id, String project, {String? server, int age = 4, Json extra = const {}}) => Session.fromJson({
  'id': id,
  'projectId': project,
  'title': 'claude',
  'agent': 'claude',
  'createdAt': _now - age * 60000,
  'status': 'running',
  'topic': '跑一下测试，看看哪里有问题',
  'cli': {'state': 'idle', 'since': _now - age * 60000},
  'server': ?server,
  ...extra,
});

/// 本機一個項目兩個會話；其他伺服器照 [remotes] 的狀態各一台（第一台叫「构建机」，項目 api-server 裡三個會話：一個
/// 閒著、一個在等你批准、一個置頂）。
class _Workspace extends Workspace {
  _Workspace({List<String> remotes = const ['online'], String rootName = '本机', String rootAddress = 'http://fake'})
    : super(Servers(MemoryStore())) {
    local = _Space('local', rootName, _Api('local', sent), address: rootAddress)
      ..capabilities = {'batch': true, 'history': true}
      ..loaded = true
      ..link = Link.online
      ..projects = [const Project(id: 'p1', name: 'web-app', path: '/srv/web-app')]
      ..sessions = [_session('a1', 'p1', age: 3), _session('a2', 'p1')];
    for (final (index, state) in remotes.indexed) {
      final id = 'srv$index';
      final name = index == 0 ? '构建机' : '测试机 $index';
      final space = _Space(id, name, _Api(id, sent), relay: id)
        ..remote = RemoteServer(
          id: id,
          name: name,
          url: 'http://127.0.0.1:1500$index/',
          os: 'linux',
          state: state == 'denied' ? 'unauthorized' : state,
          error: state == 'offline' ? '无法建立连接' : null,
        )
        ..link = switch (state) {
          'offline' => Link.offline,
          'denied' => Link.denied,
          'disconnected' => Link.disconnected,
          _ => Link.online,
        }
        ..loaded = state == 'online';
      if (state == 'online') {
        space
          ..projects = [Project(id: 'q$index', name: 'api-server', path: '/srv/api', server: id)]
          ..sessions = [
            _session('r${index}a', 'q$index', server: id, age: 4),
            _session(
              'r${index}b',
              'q$index',
              server: id,
              age: 3,
              extra: {
                'approval': {'id': 'ap', 'tool': 'Bash', 'summary': 'npm ci'},
              },
            ),
            _session('r${index}c', 'q$index', server: id, age: 5, extra: {'pinnedAt': _now - 60000}),
          ];
      }
      relaySpaces.add(space);
    }
  }

  final sent = <Sent>[];
  late final _Space local;
  final relaySpaces = <_Space>[];

  final connections = <(String, bool)>[];

  @override
  List<ServerSpace> get directs => const [];

  @override
  List<ServerSpace> get spaces => [
    local,
    for (final space in relaySpaces)
      if (space.remote?.state != 'disconnected') space,
  ];

  @override
  List<ServerSpace> get relays => relaySpaces;

  @override
  Future<void> setConnection(String server, bool connected) async => connections.add((server, connected));

  void notify() => notifyListeners();
}

/// 結果：打開的會話、提示的功能、拿掉的會話、新建會話的目標專案。
class _Outcome {
  final selected = <String>[];
  final missing = <String>[];
  final removed = <Set<String>>[];
  final created = <String?>[];
}

Widget _sidebar(
  _Workspace workspace,
  _Outcome outcome, {
  bool mobile = true,
  String? activeId,
  void Function({String? server})? onSettings,
  VoidCallback? onSwitchServer,
}) => Sidebar(
  workspace: workspace,
  activeId: activeId,
  openIds: const {},
  onSelect: (session) => outcome.selected.add(session.id),
  onClose: () {},
  onNew: (project) => outcome.created.add(project?.id),
  onMissing: outcome.missing.add,
  onSettings: onSettings,
  onSwitchServer: onSwitchServer,
  onRemoved: outcome.removed.add,
  mobile: mobile,
);

/// 手機：402×874 的畫面，左邊 340 寬的抽屜（底色與右邊的線照抽屜）；電腦：1280×860、滑鼠操作，左邊 272 寬的會話欄。
/// 抽屜裡放自己的 Overlay：「⋯」的選單畫在裡面，截圖截得到（截整個 MaterialApp 會是 3 倍）。
Future<_Outcome> _show(
  WidgetTester tester,
  _Workspace workspace, {
  Brightness brightness = Brightness.light,
  bool desktop = false,
  String? activeId,
  bool narrow = false,
  void Function({String? server})? onSettings,
  VoidCallback? onSwitchServer,
}) async {
  final outcome = _Outcome();
  if (narrow) {
    // 窄的電腦視窗（寬不到 768、滑鼠操作）：手機版的抽屜。
    tester.view.physicalSize = const Size(700, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  } else if (desktop) {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  } else {
    await phone(tester);
  }
  Widget panel(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Align(
      alignment: Alignment.topLeft,
      child: RepaintBoundary(
        key: const ValueKey('sidebar'),
        child: SizedBox(
          width: desktop ? 272 * desktopPx : (narrow ? 340 * desktopPx : 340),
          child: Overlay(
            initialEntries: [
              // 照 App 的外框：電腦版（desktop_shell.dart）的 Container 讓出右邊那條線；手機的抽屜（ui/drawer.dart）是
              // DecoratedBox，線壓在內容上（會話欄 340 寬，跟網頁端的抽屜一樣）。
              OverlayEntry(
                builder: (context) => desktop
                    ? Container(
                        decoration: BoxDecoration(
                          color: c.sidebarBg,
                          border: Border(right: BorderSide(color: c.sidebarBorder)),
                        ),
                        child: _sidebar(
                          workspace,
                          outcome,
                          mobile: false,
                          activeId: activeId,
                          onSettings: onSettings,
                          onSwitchServer: onSwitchServer,
                        ),
                      )
                    : DecoratedBox(
                        decoration: BoxDecoration(
                          color: c.bg,
                          border: Border(right: BorderSide(color: c.border)),
                        ),
                        child: _sidebar(
                          workspace,
                          outcome,
                          activeId: activeId,
                          onSettings: onSettings,
                          onSwitchServer: onSwitchServer,
                        ),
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
        touch: !desktop && !narrow,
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
  return outcome;
}

/// 收起會話欄（它的時鐘每秒走一次）。
Future<void> _close(WidgetTester tester) => tester.pumpWidget(const SizedBox());

Finder _label(String text) => find.bySemanticsLabel(text);

Future<void> _tap(WidgetTester tester, String label) => _press(tester, _label(label).first);

/// 動作列上的一顆（「置顶」也是置頂區的標題，只在動作列裡找）。
Future<void> _act(WidgetTester tester, String label) =>
    _press(tester, find.descendant(of: find.byType(SelectionBar), matching: _label(label)));

Future<void> _press(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  // 跟著 Ticker 走的動畫（動作列、選單淡入）第一格是起點：先走一格再走時間，淡入完了無障礙樹才有裡面的按鈕。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('进入选择：每列换成勾选框，资料夹整个选，全选，底部换成动作列；取消离开', (tester) async {
    final workspace = _Workspace();
    await _show(tester, workspace);
    expect(find.text('新会话'), findsOneWidget);
    await _tap(tester, '选择多个会话');
    expect(find.text('选择会话'), findsOneWidget);
    expect(find.text('新会话'), findsNothing);
    expect(_label('完成选择'), findsOneWidget);
    // 资料夹标题换成勾选框，「⋯」「+」都不在了；其他服务器那一组的「⋯」还在。
    expect(_label('选择 web-app 里的全部会话'), findsOneWidget);
    expect(_label('在 web-app 中新建会话'), findsNothing);
    expect(_label('服务器「构建机」的更多操作'), findsOneWidget);
    // 没选时动作都按不下。
    expect(tester.getSemantics(_label('删除')).flagsCollection.isEnabled.toString(), endsWith('isFalse'));

    await _tap(tester, '选择 web-app 里的全部会话');
    expect(find.text('已选 2 个'), findsOneWidget);
    expect(tester.getSemantics(_label('选择 web-app 里的全部会话')).flagsCollection.isChecked.toString(), endsWith('isTrue'));
    // 再点一列（已选的 web-app 会话，位于置顶列之后）取消它：资料夹是「部分勾选」。
    await tester.tap(_label('跑一下测试，看看哪里有问题').at(1));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已选 1 个'), findsOneWidget);
    expect(tester.getSemantics(_label('选择 web-app 里的全部会话')).flagsCollection.isChecked.toString(), endsWith('mixed'));
    await _tap(tester, '全选');
    expect(find.text('已选 5 个'), findsOneWidget);
    expect(find.text('全不选'), findsOneWidget);
    await _tap(tester, '全不选');
    expect(find.text('选择会话'), findsOneWidget);

    // 选择时点会话列不打开它。
    await tester.tap(_label('跑一下测试，看看哪里有问题').first);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已选 1 个'), findsOneWidget);
    await _tap(tester, '取消');
    expect(find.text('新会话'), findsOneWidget);
    expect(_label('选择 web-app 里的全部会话'), findsNothing);
    // 离开之后点会话列照常打开。
    await tester.tap(_label('跑一下测试，看看哪里有问题').first);
    expect(find.text('选择会话'), findsNothing);
    await _close(tester);
  });

  testWidgets('批量操作照会话所在的服务器分开送：置顶本机的与其他服务器的，做完离开选择', (tester) async {
    final workspace = _Workspace();
    await _show(tester, workspace);
    await _tap(tester, '选择多个会话');
    await _tap(tester, '选择 web-app 里的全部会话');
    await _tap(tester, '选择 api-server 里的全部会话');
    expect(find.text('已选 4 个'), findsOneWidget);
    await _act(tester, '置顶');
    // 本機資料夾排在其他伺服器上面，選的順序照畫面：本機先送，再送中轉機。
    expect(
      [for (final sent in workspace.sent) (sent.server, sent.path, jsonEncode(sent.body))],
      [
        (
          'local',
          '/sessions/batch',
          jsonEncode({
            'action': 'pin',
            'ids': ['a2', 'a1'],
          }),
        ),
        (
          'srv0',
          '/sessions/batch',
          jsonEncode({
            'action': 'pin',
            'ids': ['r0a', 'r0b'],
          }),
        ),
      ],
    );
    expect(find.text('新会话'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('删除先确认，确认键 0.6 秒内按不下；部分失败时说明哪些没做成，只留下没做成的', (tester) async {
    final workspace = _Workspace();
    workspace.local.fake.failing['a2'] = '会话不存在';
    final outcome = await _show(tester, workspace, activeId: 'a1');
    await _tap(tester, '选择多个会话');
    await _tap(tester, '选择 web-app 里的全部会话');
    await _act(tester, '删除');
    expect(
      find.text('删除 2 个会话？其中 2 个正在运行，会先结束 CLI 进程；只移除 Tap-Code 的记录与输出回放，CLI 自己的对话记录不受影响，之后仍可从历史对话恢复。'),
      findsOneWidget,
    );
    expect(find.text('全选'), findsNothing);
    await tester.tap(_label('结束并删除'));
    await tester.pump();
    expect(workspace.sent, isEmpty);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(_label('结束并删除'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(workspace.sent.single.body, {
      'action': 'delete',
      'ids': ['a2', 'a1'],
    });
    expect(find.text('1 个没有删除：会话不存在'), findsOneWidget);
    expect(find.text('已选 1 个'), findsOneWidget);
    // 删掉的那一个先从清单拿掉，交给工作区（正在看的被拿掉时离开它）。
    expect(outcome.removed, [
      {'a1'},
    ]);
    expect(workspace.local.sessions.map((session) => session.id), ['a2']);
    await _close(tester);
  });

  testWidgets('确认打开时 Esc 先收起确认，再按一次才离开选择', (tester) async {
    final workspace = _Workspace();
    await _show(tester, workspace, desktop: true);
    await _tap(tester, '选择多个会话');
    await _tap(tester, '选择 web-app 里的全部会话');
    await _act(tester, '结束');
    expect(find.text('结束 2 个正在运行的 CLI 进程？进程会立即终止，保留的输出仍可查看。'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已选 2 个'), findsOneWidget);
    expect(find.text('结束 2 个正在运行的 CLI 进程？进程会立即终止，保留的输出仍可查看。'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已选 2 个'), findsNothing);
    await _close(tester);
  });

  testWidgets('电脑上 ⌘／Ctrl 点一下直接进入选择，Shift 点选从正在看的那一列选到这一列', (tester) async {
    final workspace = _Workspace();
    final outcome = await _show(tester, workspace, desktop: true, activeId: 'r0c');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.tap(_label('跑一下测试，看看哪里有问题').last);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已选 1 个'), findsOneWidget);
    expect(outcome.selected, isEmpty);
    await _tap(tester, '完成选择');
    // 置顶的那一列（正在看的）到中转机资料夹的第一列：置顶、web-app 两列、api-server 一列。
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(_label('跑一下测试，看看哪里有问题').at(3));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已选 4 个'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('隐藏已结束的：不必确认，底部提示可以撤销', (tester) async {
    final workspace = _Workspace(remotes: const []);
    // 這個案例驗批次動作，不驗建立時間排序；共用時間避免跨毫秒建立時順序偶爾對調。
    final created = _now - 4 * 60000;
    workspace.local.sessions = [
      _session('a1', 'p1', extra: {'status': 'exited'}),
      _session('a2', 'p1'),
    ];
    final outcome = await _show(tester, workspace);
    // 已结束的会话收在项目文件夹最下面一列「已结束 1 个」，右侧眼睛图标一键隐藏并支持撤销。
    expect(find.text('清理'), findsNothing);
    expect(find.text('确认清理'), findsNothing);
    expect(find.text('已结束 1 个'), findsOneWidget);
    // 手机侧栏会话行距紧凑平衡（单行会话不超过 40px）。
    expect(tester.getSize(_label('跑一下测试，看看哪里有问题').first).height, lessThanOrEqualTo(40));
    await _tap(tester, '展开已结束的会话');
    await _tap(tester, '隐藏 web-app 里 1 个已结束的会话');
    expect(workspace.sent.single.body, {
      'action': 'hide',
      'ids': ['a1'],
    });
    expect(outcome.removed, [
      {'a1'},
    ]);
    expect(find.text('已隐藏「跑一下测试，看看哪里有问题」'), findsOneWidget);
    await _tap(tester, '撤销');
    expect(workspace.sent.last.body, {
      'action': 'unhide',
      'ids': ['a1'],
    });
    // 选择里的「隐藏」：已结束的不必确认，多个时写数量。
    workspace.local.sessions = [
      _session('a1', 'p1', extra: {'status': 'exited', 'createdAt': created}),
      _session('a3', 'p1', extra: {'status': 'exited', 'createdAt': created}),
      _session('a2', 'p1'),
    ];
    await _tap(tester, '选择多个会话');
    await _tap(tester, '选择 web-app 里已结束的 2 个会话');
    expect(find.text('已选 2 个'), findsOneWidget);
    await _act(tester, '恢复');
    expect(workspace.sent.last.body, {
      'action': 'restore',
      'ids': ['a1', 'a3'],
    });
    await _tap(tester, '选择多个会话');
    await _tap(tester, '选择 web-app 里已结束的 2 个会话');
    await _act(tester, '隐藏');
    expect(workspace.sent.last.body, {
      'action': 'hide',
      'ids': ['a1', 'a3'],
    });
    expect(find.text('已隐藏 2 个会话'), findsOneWidget);
    // 6 秒后收起。
    await tester.pump(const Duration(seconds: 7));
    expect(find.text('已隐藏 2 个会话'), findsNothing);
    await _close(tester);
  });

  testWidgets('本机排在其他服务器前面并显示「本机」分组头；其他服务器带「中转」微标签与待处理数量；可收起整台', (tester) async {
    final workspace = _Workspace();
    await _show(tester, workspace);
    expect(_label('构建机'), findsOneWidget);
    expect(find.text('中转'), findsOneWidget);
    expect(find.text('全部连接 (2)'), findsOneWidget);
    // 存在中轉伺服器時顯示「本机」分組頭（另底部工具列常駐本機晶片，共兩處「本机」），且不重複列出「等你回应」區塊，改在標題旁顯示「待处理 1」篩選切換。
    expect(find.text('本机'), findsNWidgets(2));
    expect(tester.getRect(_label('本机').first).top, lessThan(tester.getRect(_label('web-app')).top));
    expect(find.text('1'), findsOneWidget);
    expect(find.text('待处理 1'), findsOneWidget);
    expect(_label('api-server'), findsOneWidget);
    // 置顶的那一列第二行写是哪台、哪个项目。
    expect(find.text('构建机 · api-server'), findsOneWidget);
    // 本機資料夾排在中轉伺服器前面。
    expect(tester.getRect(_label('web-app')).top, lessThan(tester.getRect(_label('api-server')).top));
    await _tap(tester, '构建机');
    expect(_label('api-server'), findsNothing);
    await _close(tester);
  });

  testWidgets('连不上、登录失效保留异常说明；主动断开的中转收拢至列表底部单行精简列并附行内「连接」', (tester) async {
    final workspace = _Workspace(remotes: const ['offline', 'denied', 'disconnected']);
    final outcome = await _show(tester, workspace);
    expect(find.text('连接中断'), findsOneWidget);
    expect(find.text('登录已失效'), findsOneWidget);
    expect(find.text('已断开'), findsOneWidget);
    expect(find.textContaining('无法连接：无法建立连接。正在重试…'), findsOneWidget);
    expect(find.textContaining('本机在这台服务器上的登录已失效，请重新连接。'), findsOneWidget);
    // 主動斷開不再於列表中間渲染三行長段落，改為底部單行精簡列（≤40px 高）。
    expect(find.textContaining('已断开连接，不显示这台的会话，也不接收它的提醒。'), findsNothing);
    expect(tester.getSize(_label('测试机 2')).height, lessThanOrEqualTo(40));
    expect(tester.getRect(_label('测试机 2')).top, greaterThan(tester.getRect(_label('测试机 1')).bottom));
    await _tap(tester, '连接');
    expect(workspace.connections, [('srv2', true)]);
    await _tap(tester, '重新连接');
    expect(outcome.missing, ['服务器']);
    await _close(tester);
  });

  testWidgets('中轉閒置自動斷開時原因保留於無障礙提示、不佔多行段落，底部單行「连接」可恢復同一台', (tester) async {
    final workspace = _Workspace(remotes: const ['disconnected']);
    workspace.relaySpaces.single.remote = const RemoteServer(
      id: 'srv0',
      name: '构建机',
      url: 'http://127.0.0.1:15000/',
      state: 'disconnected',
      error: '连续5分钟未打开此服务器的会话，已自动断开连接',
    );
    await _show(tester, workspace);
    expect(find.text('经本机转发 · 本机设备共用'), findsNothing);
    expect(tester.getSemantics(_label('构建机')).hint, contains('经本机转发'));
    expect(tester.getSemantics(_label('构建机')).hint, contains('连续5分钟未打开此服务器的会话，已自动断开连接'));
    expect(find.textContaining('点击「连接」即可恢复。'), findsNothing);
    await _tap(tester, '连接');
    expect(workspace.connections, [('srv0', true)]);
    await _close(tester);
  });

  testWidgets('那台的「⋯」：断开连接、管理转发连接…', (tester) async {
    final workspace = _Workspace();
    final outcome = await _show(tester, workspace);
    await _tap(tester, '服务器「构建机」的更多操作');
    expect(_label('断开连接'), findsOneWidget);
    expect(_label('管理转发连接…'), findsOneWidget);
    expect(find.text('本机设备共用'), findsNWidgets(2));
    // 选单往下拉，左右不超出抽屉（340 宽，离边 8）。
    // 選單的一項（選單左右各有 4 的內距）。
    final menu = tester.getRect(_label('断开连接'));
    expect(menu.right, lessThanOrEqualTo(332.5 - 4));
    expect(menu.top, greaterThan(tester.getRect(_label('服务器「构建机」的更多操作')).bottom));
    await _tap(tester, '断开连接');
    expect(workspace.connections, [('srv0', false)]);
    expect(_label('管理转发连接…'), findsNothing);
    await _tap(tester, '服务器「构建机」的更多操作');
    await _tap(tester, '管理转发连接…');
    expect(outcome.missing, ['服务器']);
    await _close(tester);
  });

  for (final desktop in [false, true]) {
    for (final brightness in lightOnly) {
      testWidgets('已保存的伺服器不混入會話分組，頂部「全部连接 (2) ▾」單入口整合篩選與直連切換（${desktop ? '電腦' : '手機'}、${brightness.name}）', (
        tester,
      ) async {
        final workspace = _Workspace(rootName: '当前服务器');
        await workspace.servers.add(
          const Server(id: 'local', name: '当前服务器', address: 'http://fake', token: 't'),
          remember: true,
        );
        await workspace.servers.add(
          const Server(id: 'saved', name: '未选择的服务器', address: 'http://saved', token: 't'),
          remember: true,
        );
        final opened = <String?>[];
        await _show(
          tester,
          workspace,
          desktop: desktop,
          brightness: brightness,
          onSettings: ({String? server}) => opened.add(server),
        );
        expect(find.text('全部连接 (2)'), findsOneWidget);
        expect(find.bySemanticsLabel('切换服务器：全部连接 (2)'), findsOneWidget);
        expect(find.text('当前服务器'), findsWidgets);
        expect(find.text('直连'), findsOneWidget);
        expect(find.text('中转'), findsOneWidget);
        expect(find.text('未选择的服务器'), findsNothing);
        expect(find.text('直接连接 · 仅此设备'), findsNothing);
        expect(find.text('经本机转发 · 本机设备共用'), findsNothing);
        expect(tester.getSemantics(_label('构建机')).hint, contains('经本机转发'));

        // 點擊頂部統一入口：同時呈現工作區範圍篩選、其他直連伺服器與「添加或管理服务器…」入口。
        await _tap(tester, '切换服务器：全部连接 (2)');
        expect(find.text('当前工作区筛选'), findsOneWidget);
        expect(find.text('切换至其他直连服务器'), findsOneWidget);
        expect(find.text('未选择的服务器'), findsOneWidget);
        expect(find.text('添加或管理服务器…'), findsOneWidget);
        Navigator.of(tester.element(find.text('当前工作区筛选'))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await expectLater(
          find.byKey(const ValueKey('sidebar')),
          matchesGoldenFile('goldens/sidebar_connections_${desktop ? 'desktop' : 'phone'}_${brightness.name}.png'),
        );
        final mouse = desktop ? await tester.createGesture(kind: PointerDeviceKind.mouse) : null;
        if (mouse != null) {
          await mouse.addPointer(location: tester.getCenter(_label('构建机')));
          await tester.pump();
        }
        await _tap(tester, '服务器「构建机」的更多操作');
        expect(_label('管理转发连接…'), findsOneWidget);
        expect(_label('管理直接连接…'), findsNothing);
        await _tap(tester, '管理转发连接…');
        expect(opened, ['srv0']);
        await mouse?.removePointer();
        expect(tester.takeException(), isNull);
        await _close(tester);
        workspace.dispose();
      });
    }
  }

  testWidgets('单入口范围筛选：仅有一台直连加中转时仍显示「全部连接 (2)」，筛选单台省去外层树壳层并联动主机晶片，「× 全部」一键复位', (tester) async {
    final workspace = _Workspace();
    await _show(tester, workspace);
    // 即使 servers.list 未保存第二台直连，有中转连接时照常显示顶部「全部连接 (2) ▾」。
    expect(find.bySemanticsLabel('切换服务器：全部连接 (2)'), findsOneWidget);
    expect(_label('web-app'), findsOneWidget);
    expect(_label('api-server'), findsOneWidget);
    expect(_label('本机'), findsWidgets);

    // 切换范围至中转「构建机」：仅显示构建机的项目与会话，省去外层服务器分组头，底部主机晶片切换为「构建机」。
    await _tap(tester, '切换服务器：全部连接 (2)');
    await tester.tap(find.text('构建机').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.bySemanticsLabel('切换服务器：构建机 · 中转'), findsOneWidget);
    expect(_label('显示全部连接'), findsOneWidget);
    expect(_label('web-app'), findsNothing);
    expect(_label('api-server'), findsOneWidget);
    expect(_label('服务器「构建机」的更多操作'), findsNothing);
    expect(_label('构建机'), findsOneWidget); // 底部 _MachineChip 已联动为「构建机」

    // 点击行内「× 全部」（显示全部连接）一键恢复全部机器检视。
    await _tap(tester, '显示全部连接');
    expect(find.bySemanticsLabel('切换服务器：全部连接 (2)'), findsOneWidget);
    expect(_label('web-app'), findsOneWidget);
    expect(_label('api-server'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('远端直连根服务器准确显示真实主机名称与「直连」微标签，绝不误标为「本机」', (tester) async {
    final workspace = _Workspace(rootName: '本机', rootAddress: 'https://tokyo.example.com:3001');
    await _show(tester, workspace);
    expect(find.text('tokyo.example.com:3001'), findsNWidgets(2)); // 根伺服器分組頭 + 底部主機晶片
    expect(find.text('直连'), findsOneWidget);
    expect(find.text('本机'), findsNothing);
    await _close(tester);
  });

  testWidgets('多项目在原位置保留且各项目内「已结束 N 个」默认折叠：独立展开收起、当前查看的已结束会话保留上方、一键隐藏可撤销，孤儿分组默认展开', (tester) async {
    final workspace = _Workspace(remotes: const ['online']);
    workspace.local.projects = const [
      Project(id: 'p-active', name: 'active-proj', path: '/srv/active'),
      Project(id: 'p-ended', name: 'ended-proj', path: '/srv/ended'),
      Project(id: 'p-idle', name: 'idle-proj', path: '/srv/idle'),
    ];
    workspace.local.sessions = [
      _session('s-live', 'p-active', age: 2, extra: {'topic': '正在开发的新功能'}),
      _session('s-hib', 'p-active', age: 10, extra: {'topic': '休眠留驻的对话', 'status': 'exited', 'hibernated': true}),
      _session('s-act-old-1', 'p-active', age: 20, extra: {'topic': '正在查看的已结束对话', 'status': 'exited'}),
      _session('s-act-old-2', 'p-active', age: 30, extra: {'topic': '另一条已结束对话', 'status': 'exited'}),
      _session(
        's-today',
        'p-ended',
        age: 5,
        extra: {
          'topic': '今天刚结束的修复',
          'status': 'exited',
          'activity': {'lastOutputAt': _now - 5 * 60000},
        },
      ),
      _session(
        's-earlier',
        'p-ended',
        age: 300,
        extra: {
          'topic': '早先完成的重构',
          'status': 'exited',
          'activity': {'lastOutputAt': _now - 300 * 60000},
        },
      ),
      _session('s-orphan', 'p-missing', age: 400, extra: {'topic': '已删项目的残留对话', 'status': 'exited'}),
    ];
    workspace.relaySpaces.single
      ..projects = const [
        Project(id: 'r-ended', name: 'relay-ended', path: '/srv/relay-ended', server: 'srv0'),
        Project(id: 'r-idle', name: 'relay-idle', path: '/srv/relay-idle', server: 'srv0'),
      ]
      ..sessions = [
        _session('rs-1', 'r-ended', server: 'srv0', age: 15, extra: {'topic': '远端已结束会话', 'status': 'exited'}),
      ];

    final outcome = await _show(tester, workspace, activeId: 's-act-old-1');
    // 默认「全部」检视（排在「活跃」前面）：不生成任何底部归档抽屉，本机与中转服务器的所有活跃项目、纯已结束项目、0 会话空闲项目均留在各自原位。
    expect(tester.getRect(_label('全部')).left, lessThan(tester.getRect(_label('活跃')).left));
    expect(tester.getSemantics(_label('全部')).flagsCollection.isToggled.toString(), endsWith('isTrue'));
    expect(find.textContaining('近期已结束与空闲项目'), findsNothing);
    expect(_label('active-proj'), findsOneWidget);
    expect(_label('ended-proj'), findsOneWidget);
    expect(_label('idle-proj'), findsOneWidget);
    expect(_label('已删除的项目'), findsOneWidget);
    expect(_label('relay-ended'), findsOneWidget);
    expect(_label('relay-idle'), findsOneWidget);
    expect(tester.getRect(_label('active-proj')).top, lessThan(tester.getRect(_label('ended-proj')).top));
    expect(tester.getRect(_label('ended-proj')).top, lessThan(tester.getRect(_label('idle-proj')).top));

    // active-proj 内：运行中与休眠会话留在上方，正在查看的已结束会话（activeId）在收合时也列在上方（已结束计数为 N-1 = 1）。
    expect(find.text('正在开发的新功能'), findsOneWidget);
    expect(find.text('休眠留驻的对话'), findsOneWidget);
    expect(find.text('正在查看的已结束对话'), findsOneWidget);
    expect(find.text('另一条已结束对话'), findsNothing);

    // 孤儿分组「已删除的项目」在存在活跃会话时依然默认展开，方便用户及时察觉并清理。
    expect(find.text('已删项目的残留对话'), findsOneWidget);

    // ended-proj 与 relay-ended 的已结束会话默认折叠在各自项目内的「已结束 N 个」下。
    expect(find.text('今天刚结束的修复'), findsNothing);
    expect(find.text('早先完成的重构'), findsNothing);
    expect(find.text('远端已结束会话'), findsNothing);
    expect(find.text('已结束 2 个'), findsOneWidget);

    // 点击纯已结束项目的文件夹标题收起／展开整个文件夹，不劫持「已结束 N 个」的折叠状态。
    await _tap(tester, 'ended-proj');
    expect(find.text('已结束 2 个'), findsNothing);
    await _tap(tester, 'ended-proj');
    expect(find.text('已结束 2 个'), findsOneWidget);
    expect(find.text('今天刚结束的修复'), findsNothing);

    // 展开 ended-proj 内的「已结束 2 个」（第 2 个「展开已结束的会话」，第 1 个属于 active-proj）：仅展开 ended-proj，不影响 active-proj 与 relay-ended。
    await _press(tester, _label('展开已结束的会话').at(1));
    expect(find.text('今天刚结束的修复'), findsOneWidget);
    expect(find.text('早先完成的重构'), findsOneWidget);
    expect(find.text('另一条已结束对话'), findsNothing);
    expect(find.text('远端已结束会话'), findsNothing);

    // 展开 active-proj 的「已结束」后，正在查看的已结束会话留在原处（总数恢复为「已结束 2 个」），右侧隐藏键只隐藏非当前查看的那 1 条并可撤销。
    await _press(tester, _label('展开已结束的会话').first);
    expect(find.text('另一条已结束对话'), findsOneWidget);
    expect(find.text('正在查看的已结束对话'), findsOneWidget);
    expect(find.text('已结束 2 个'), findsNWidgets(2));
    await _tap(tester, '隐藏 active-proj 里 1 个已结束的会话');
    expect(workspace.sent.last.body, {
      'action': 'hide',
      'ids': ['s-act-old-2'],
    });
    expect(find.text('已隐藏「另一条已结束对话」'), findsOneWidget);
    await _tap(tester, '撤销');
    expect(workspace.sent.last.body, {
      'action': 'unhide',
      'ids': ['s-act-old-2'],
    });

    // 空闲项目单行标题可直接新建会话。
    await _tap(tester, '在 idle-proj 中新建会话');
    expect(outcome.created, ['p-idle']);
    await _close(tester);
  });

  testWidgets('桌面端鼠标悬停项目标题不隐藏「已结束 N 个」，悬停「已结束 N 个」显示右侧一键隐藏按钮', (tester) async {
    final workspace = _Workspace(remotes: const []);
    workspace.local.projects = const [
      Project(id: 'p-active', name: 'active-proj', path: '/srv/active'),
      Project(id: 'p-ended', name: 'ended-proj', path: '/srv/ended'),
    ];
    workspace.local.sessions = [
      _session('s-live', 'p-active', age: 2, extra: {'topic': '运行中会话'}),
      _session('s-old-1', 'p-active', age: 20, extra: {'topic': '旧会话甲', 'status': 'exited'}),
      _session('s-old-2', 'p-ended', age: 30, extra: {'topic': '旧会话乙', 'status': 'exited'}),
    ];

    await _show(tester, workspace, desktop: true);
    expect(find.text('已结束 1 个'), findsNWidgets(2));

    double hideOpacity(String projectName) {
      final target = find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == '隐藏 $projectName 里 1 个已结束的会话',
      );
      expect(target, findsOneWidget);
      final opacities = tester.widgetList<Opacity>(find.ancestor(of: target, matching: find.byType(Opacity)));
      return opacities.fold(1.0, (acc, w) => acc * w.opacity);
    }

    double endedTextOpacity(int index) {
      expect(find.text('已结束 1 个'), findsNWidgets(2));
      final opacities = tester.widgetList<Opacity>(
        find.ancestor(of: find.text('已结束 1 个').at(index), matching: find.byType(Opacity)),
      );
      return opacities.fold(1.0, (acc, w) => acc * w.opacity);
    }

    // 未悬停时，「已结束 1 个」始终清晰可见，右侧隐藏按钮透明隐藏。
    expect(endedTextOpacity(0), 1.0);
    expect(endedTextOpacity(1), 1.0);
    expect(hideOpacity('active-proj'), 0.0);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: tester.getCenter(_label('active-proj')));
    await tester.pump();

    // 鼠标移上 active-proj 与 ended-proj 文件夹标题时：下方「已结束 1 个」保持完全可见、不消失不跳动。
    expect(find.text('已结束 1 个'), findsNWidgets(2));
    expect(endedTextOpacity(0), 1.0);
    await mouse.moveTo(tester.getCenter(_label('ended-proj')));
    await tester.pump();
    expect(find.text('已结束 1 个'), findsNWidgets(2));
    expect(endedTextOpacity(1), 1.0);

    // 鼠标移上 active-proj 的「已结束 1 个」那一列时：该列依然可见，且右侧眼睛隐藏按钮显现并可点击。
    await mouse.moveTo(tester.getCenter(_label('展开已结束的会话').first));
    await tester.pump();
    expect(endedTextOpacity(0), 1.0);
    expect(hideOpacity('active-proj'), 1.0);
    expect(hideOpacity('ended-proj'), 0.0);

    final hideCenter = tester.getCenter(_label('隐藏 active-proj 里 1 个已结束的会话'));
    await mouse.down(hideCenter);
    await tester.pump();
    await mouse.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(workspace.sent.single.body, {
      'action': 'hide',
      'ids': ['s-old-1'],
    });
    await tester.pump(const Duration(seconds: 7));
    await _close(tester);
  });

  testWidgets('点击「活跃」仅保留运行中与已休眠会话并隐藏纯已结束及空闲项目，无活跃会话及空工作区提示准确', (tester) async {
    final workspace = _Workspace(remotes: const []);
    workspace.local.projects = const [
      Project(id: 'p-active', name: 'active-proj', path: '/srv/active'),
      Project(id: 'p-hib', name: 'hib-proj', path: '/srv/hib'),
      Project(id: 'p-ended', name: 'ended-proj', path: '/srv/ended'),
      Project(id: 'p-idle', name: 'idle-proj', path: '/srv/idle'),
    ];
    workspace.local.sessions = [
      _session('s-live', 'p-active', age: 2, extra: {'topic': '正在运行的对话'}),
      _session('s-act-ended', 'p-active', age: 25, extra: {'topic': '已结束的旧对话', 'status': 'exited'}),
      _session('s-hib', 'p-hib', age: 8, extra: {'topic': '已休眠的对话', 'status': 'exited', 'hibernated': true}),
      _session('s-ended', 'p-ended', age: 40, extra: {'topic': '纯已结束项目的对话', 'status': 'exited'}),
    ];

    await _show(tester, workspace);
    expect(_label('active-proj'), findsOneWidget);
    expect(_label('hib-proj'), findsOneWidget);
    expect(_label('ended-proj'), findsOneWidget);
    expect(_label('idle-proj'), findsOneWidget);
    expect(find.text('已结束 1 个'), findsNWidgets(2));

    // 切换至「活跃」：仅保留含运行中或已休眠会话的项目，隐藏纯已结束项目、空闲项目及项目内的「已结束 N 个」。
    await _tap(tester, '活跃');
    expect(_label('active-proj'), findsOneWidget);
    expect(find.text('正在运行的对话'), findsOneWidget);
    expect(_label('hib-proj'), findsOneWidget);
    expect(find.text('已休眠的对话'), findsOneWidget);
    expect(find.text('已结束 1 个'), findsNothing);
    expect(_label('ended-proj'), findsNothing);
    expect(_label('idle-proj'), findsNothing);

    // 点击「全部」：所有项目原位恢复。
    await _tap(tester, '全部');
    expect(_label('ended-proj'), findsOneWidget);
    expect(_label('idle-proj'), findsOneWidget);
    expect(find.text('已结束 1 个'), findsNWidgets(2));

    // 当所有会话都已结束（无运行中或已休眠会话）时，切至「活跃」显示空提示。
    workspace.local.sessions = [
      _session('s-ended', 'p-ended', age: 40, extra: {'topic': '纯已结束项目的对话', 'status': 'exited'}),
    ];
    workspace.notify();
    await tester.pump();
    await _tap(tester, '活跃');
    expect(_label('ended-proj'), findsNothing);
    expect(_label('idle-proj'), findsNothing);
    expect(find.text('当前没有运行中的活跃会话。'), findsOneWidget);

    // 0 会话且 0 项目的全新工作区在默认「全部」下显示欢迎提示。
    await _tap(tester, '全部');
    workspace.local
      ..projects = const []
      ..sessions = const [];
    workspace.notify();
    await tester.pump();
    expect(find.textContaining('尚无会话。'), findsOneWidget);
    await _close(tester);
  });

  // 「定时任务」上「N 个要看」（Sidebar.tsx 的 automations.count）：收件箱裡在等你的、做完了還沒人看過的，手機疊在圖示右上角，
  // 電腦寫在快捷列那一列的右邊。截圖跟網頁端量的 automations 情境加 NAV=1 比。
  group('定时任务的数字', () {
    _Workspace withRuns() {
      final workspace = _Workspace(remotes: const []);
      workspace.local.sessions = [
        ...workspace.local.sessions,
        _session(
          'run1',
          'p1',
          age: 2,
          extra: {
            'automation': 'a1',
            'approval': {'id': 'ap1', 'tool': 'Bash', 'summary': 'npm test'},
          },
        ),
        _session('run2', 'p1', age: 1, extra: {'automation': 'a1', 'status': 'exited'}),
      ];
      return workspace;
    }

    testWidgets('手機：圖示右上角；沒有要看的不畫', (tester) async {
      final outcome = await _show(tester, withRuns());
      expect(_label('定时任务，1 个要看'), findsOneWidget);
      await _tap(tester, '定时任务，1 个要看');
      expect(outcome.missing, ['定时任务']);
      await expectLater(find.byKey(const ValueKey('sidebar')), matchesGoldenFile('goldens/sidebar_inbox_light.png'));
      await _close(tester);
      await _show(tester, _Workspace(remotes: const []));
      expect(find.bySemanticsLabel(RegExp('^定时任务，')), findsNothing);
      expect(_label('定时任务'), findsOneWidget);
      await _close(tester);
    });

    testWidgets('電腦：底部工具列的定时任务按钮带待查看提示', (tester) async {
      await _show(tester, withRuns(), desktop: true);
      expect(_label('定时任务（1 个待查看）'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/sidebar_inbox_desktop_light.png'));
      await _close(tester);
    });
  });

  // 網頁端 `.icon-button:active`：會話欄的圖示按鈕按住時 --muted 的底、--fg 的圖示（深色 oklch(0.24 …)、
  // oklch(0.985 0 0)），觸控也有；以前底色有了、圖示照舊是說明灰。按下的開關鍵（「完成选择」）按著照舊是品牌色。
  for (final brightness in Brightness.values) {
    testWidgets('手機：按著「设置」時 --muted 的底、--fg 的圖示，放開就退（${brightness.name}）', (tester) async {
      final c = brightness == Brightness.light ? TapColors.light : TapColors.dark;
      await _show(tester, _Workspace(remotes: const []), brightness: brightness);
      final settings = _label('设置');
      expect(fillOf(tester, settings), isNull);
      expect(glyphOf(tester, settings), c.mutedFg);
      final gesture = await pressOn(tester, settings, touch: true);
      expect(fillOf(tester, settings), c.muted);
      expect(glyphOf(tester, settings), c.fg);
      // 手指滑走（取消）：不打開設定。
      await gesture.cancel();
      await tester.pump();
      expect(fillOf(tester, settings), isNull);
      expect(glyphOf(tester, settings), c.mutedFg);
      await _close(tester);
    });
  }

  // 核對底部按鈕與膠囊尺寸：手機底部的兩顆按鈕對齊 31.6、電腦底部的主機名稱後面帶「·」，
  // 連線狀態那一組沒有靠右。
  group('底部列', () {
    testWidgets('手機：統一底欄 46 高含 5 顆工具（34 見方）與右側緊湊本机晶片，只讀連線狀態移至頂欄', (tester) async {
      final workspace = _Workspace(remotes: const []);
      workspace.local.machine.value = {
        'cpu': 65,
        'memory': {'used': 40, 'total': 100},
      };
      await _show(tester, workspace);
      final settings = tester.getRect(_label('设置'));
      final usage = tester.getRect(_label('用量统计'));
      final automations = tester.getRect(_label('定时任务'));
      final history = tester.getRect(_label('历史对话'));
      final plugins = tester.getRect(_label('插件'));
      for (final button in [settings, usage, automations, history, plugins]) {
        expect(button.width, closeTo(34, 0.01));
        expect(button.height, closeTo(34, 0.01));
        expect(button.center.dy, closeTo(874 - 45 / 2, 0.5));
      }
      expect(settings.left, closeTo(6, 0.01));
      expect(usage.left, closeTo(42, 0.05));
      expect(automations.left, closeTo(78, 0.05));
      expect(history.left, closeTo(114, 0.05));
      expect(plugins.left, closeTo(150, 0.05));
      final chip = tester.getRect(_label('本机：CPU 65% · 内存 40%'));
      expect(chip.height, closeTo(26, 0.05));
      expect(chip.right, closeTo(340 - 10, 0.5));
      expect(chip.left, greaterThan(plugins.right));
      // 圖示 16。
      final glyph = tester.getRect(find.descendant(of: _label('设置'), matching: find.byType(TapIconView)));
      expect(glyph.width, closeTo(16, 0.01));
      expect(glyph.center.dx, closeTo(settings.center.dx, 0.01));
      // 連線狀態微膠囊位於手機頂欄（高 48）；圓點與「已连接」隔 5.5。
      final dot = tester.getRect(find.byType(LinkDot).first);
      final state = tester.getRect(find.text('已连接'));
      expect(state.top, lessThan(48));
      expect(state.left - dot.right, closeTo(5.5, 0.2));
      await _close(tester);
    });

    // 窄的電腦視窗（滑鼠操作、手機版的抽屜）：統一底欄 46 高，5 顆工具照滑鼠 32 見方從 6 起排，右側緊湊本机晶片。
    testWidgets('窄的電腦視窗：手機版的統一底部列 46 高，5 顆工具 32 見方從 6 起，本机晶片靠右、連線狀態在頂欄', (tester) async {
      final workspace = _Workspace(remotes: const []);
      workspace.local.machine.value = {
        'cpu': 65,
        'memory': {'used': 40, 'total': 100},
      };
      await _show(tester, workspace, narrow: true);
      final settings = tester.getRect(_label('设置'));
      final usage = tester.getRect(_label('用量统计'));
      final automations = tester.getRect(_label('定时任务'));
      final history = tester.getRect(_label('历史对话'));
      final plugins = tester.getRect(_label('插件'));
      for (final button in [settings, usage, automations, history, plugins]) {
        expect(button.width, closeTo(32, 0.01));
        expect(button.height, closeTo(32, 0.01));
        // 那一列 46 高（上緣 1 的線）：按鈕在線下面上下置中。
        expect(button.center.dy, closeTo(860 - 45 / 2, 0.5));
      }
      expect(settings.left, closeTo(6, 0.01));
      expect(usage.left, closeTo(40, 0.05));
      final chip = tester.getRect(_label('本机：CPU 65% · 内存 40%'));
      expect(chip.height, closeTo(26, 0.05));
      expect(chip.right, closeTo(340 - 10, 0.5));
      expect(chip.left, greaterThan(plugins.right));
      final state = tester.getRect(find.text('已连接'));
      expect(state.top, lessThan(56));
      await _close(tester);
    });

    testWidgets('電腦：底部工具列含设置、用量、定时任务、历史对话、插件，下排为本机晶片与靠右的连线状态', (tester) async {
      await _show(tester, _Workspace(remotes: const []), desktop: true);
      expect(_label('设置'), findsOneWidget);
      expect(_label('用量统计'), findsOneWidget);
      expect(_label('定时任务'), findsOneWidget);
      expect(_label('历史对话'), findsOneWidget);
      expect(_label('插件'), findsOneWidget);
      expect(_label('本机'), findsOneWidget);
      final state = tester.getRect(find.text('已连接'));
      // 膠囊右內距 8、底部外距 10：文字右緣貼近右側。
      expect(state.right, closeTo(253, 2));
      await _close(tester);
    });
  });

  group('截图', () {
    for (final brightness in Brightness.values) {
      // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
      if (brightness == Brightness.light) {
        testWidgets('其他服务器的一组（${brightness.name}）', (tester) async {
          await _show(tester, _Workspace(), brightness: brightness);
          await expectLater(
            find.byKey(const ValueKey('sidebar')),
            matchesGoldenFile('goldens/sidebar_servers_${brightness.name}.png'),
          );
          await _close(tester);
        });
      }

      testWidgets('连不上、登录失效、断开（${brightness.name}）', (tester) async {
        await _show(tester, _Workspace(remotes: const ['offline', 'denied', 'disconnected']), brightness: brightness);
        await expectLater(
          find.byKey(const ValueKey('sidebar')),
          matchesGoldenFile('goldens/sidebar_server_states_${brightness.name}.png'),
        );
        await _close(tester);
      });

      // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
      if (brightness == Brightness.light) {
        testWidgets('选了三个（${brightness.name}）', (tester) async {
          await _show(tester, _Workspace(), brightness: brightness);
          await _tap(tester, '选择多个会话');
          for (final index in [0, 1, 2]) {
            await tester.tap(_label('跑一下测试，看看哪里有问题').at(index));
            await tester.pump(const Duration(milliseconds: 200));
          }
          await tester.pump(const Duration(milliseconds: 300));
          await expectLater(
            find.byKey(const ValueKey('sidebar')),
            matchesGoldenFile('goldens/sidebar_select_${brightness.name}.png'),
          );
          await _close(tester);
        });
      }

      // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
      if (brightness == Brightness.light) {
        testWidgets('删除前的确认（${brightness.name}）', (tester) async {
          await _show(tester, _Workspace(), brightness: brightness);
          await _tap(tester, '选择多个会话');
          for (final index in [0, 1, 2]) {
            await tester.tap(_label('跑一下测试，看看哪里有问题').at(index));
            await tester.pump(const Duration(milliseconds: 200));
          }
          await _act(tester, '删除');
          // 確認鍵 0.6 秒後才按得下，接著 180 毫秒淡入：等它淡入完。
          await tester.pump(const Duration(milliseconds: 700));
          await tester.pump(const Duration(milliseconds: 300));
          await expectLater(
            find.byKey(const ValueKey('sidebar')),
            matchesGoldenFile('goldens/sidebar_confirm_${brightness.name}.png'),
          );
          await _close(tester);
        });
      }
    }

    testWidgets('电脑：选了三个', (tester) async {
      await _show(tester, _Workspace(), desktop: true);
      await _tap(tester, '选择多个会话');
      for (final index in [0, 1, 2]) {
        await tester.tap(_label('跑一下测试，看看哪里有问题').at(index));
        await tester.pump(const Duration(milliseconds: 200));
      }
      await tester.pump(const Duration(milliseconds: 300));
      // 電腦版整個畫面放大 14/13：截整個畫面（1 倍），會話欄在左邊 272 寬。
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/sidebar_select_desktop_light.png'));
      await _close(tester);
    });

    testWidgets('那台的「⋯」选单', (tester) async {
      await _show(tester, _Workspace());
      await _tap(tester, '服务器「构建机」的更多操作');
      await expectLater(
        find.byKey(const ValueKey('sidebar')),
        matchesGoldenFile('goldens/sidebar_server_menu_light.png'),
      );
      await _close(tester);
    });
  });
}
