// 會話欄剩餘的幾項（pages/sidebar.dart、ui/context_menu.dart，對應 web/src/Sidebar.tsx、ContextMenu.tsx）：
// - 長按（觸控）、右鍵（滑鼠）、電腦上滑過那一列的「⋯」打開那一列的選單；手指移動了不算長按，長按之後放開不算點擊。
// - 選單：置顶、重命名（那一列換成輸入框）、危險的收進「结束或删除…」那一層、刪除先確認（0.6 秒內按不下）、沒做成寫原因。
// - 「等你回应」：同一個會話同時列在最上面與資料夾裡，改名只換打開選單的那一列。
// - 方案組：組名那一列（統籌）、「N 个方案」、統籌在做什麼，點了打開統籌，箭頭收起，「比较方案」；選擇時整組勾選。
// - 「接着之前的对话」：預設收著，點了展開（記在偏好），點一段接著做（照 CLI 的恢復參數、取代舊的會話）。
// - 資料夾的「⋯」：從歷史對話繼續、重命名项目（標題換成輸入框）、移除项目（先確認）。
// - 截圖跟網頁端量的 nav 情境（app/tool/spec/sidebar.mjs）同一份資料：手機 340 寬的抽屜、電腦 272 寬。
import 'dart:convert';

import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show phone;
import 'test_now.dart';

/// 一則請求：方法、路徑、內容。
typedef Sent = ({String method, String path, Object? body});

int get _now => testNow;
int _ago(double minutes) => _now - (minutes * 60000).round();

/// 不連後端的 API：記下送了什麼；歷史對話回固定的三段，批次處理照 [failing] 回失敗的那幾個。
class _Api extends Api {
  _Api(this.sent) : super('http://fake', 't');

  final List<Sent> sent;
  final failing = <String, String>{};

  /// 開新會話（POST /sessions）失敗的原因；null 時照常開。
  String? createError;

  Object? _answer(String method, String path, Object? body) {
    if (path == '/sessions/batch') {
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
    if (method == 'POST' && path == '/sessions') {
      if (createError case final error?) throw ApiError(error, 400);
      final request = body! as Map;
      return _session('new-1', {'agent': request['agent'], 'projectId': request['projectId']});
    }
    if (path.startsWith('/history?agent=')) {
      final agent = path.substring('/history?agent='.length);
      return {
        'items': [
          if (agent == 'claude') ...[
            {
              'agentSessionId': 'h-1',
              'cwd': '/srv/web-app',
              'title': '修好构建脚本',
              'updatedAt': _ago(90),
              'projectId': 'p1',
            },
            {'agentSessionId': 'h-2', 'cwd': '/srv/other-tool', 'prompt': '帮我看看这个报错', 'updatedAt': _ago(26 * 60)},
          ],
          if (agent == 'codex')
            {
              'agentSessionId': 'h-3',
              'cwd': '/srv/web-app',
              'title': '整理依赖',
              'updatedAt': _ago(180),
              'projectId': 'p1',
            },
        ],
      };
    }
    if (path == '/projects') return const <Object?>[];
    if (path == '/sessions') return const <Object?>[];
    return const <String, Object?>{};
  }

  Future<T> _record<T>(String method, String path, Object? body) async {
    if (!path.startsWith('/history')) sent.add((method: method, path: path, body: body));
    return jsonDecode(jsonEncode(_answer(method, path, body))) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _record<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) => _record<T>('POST', path, body);

  @override
  Future<T> put<T>(String path, [Object? body]) => _record<T>('PUT', path, body);

  @override
  Future<T> patch<T>(String path, [Object? body]) => _record<T>('PATCH', path, body);

  @override
  Future<T> delete<T>(String path) => _record<T>('DELETE', path, null);

  @override
  Future<T> deleteWithin<T>(String path, Duration wait) => delete<T>(path);
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _Api fake;

  @override
  Api get api => fake;

  // 做完之後重讀清單：這裡的清單由測試自己換，不重讀。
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

/// 網頁端 nav 情境的同一份資料：正在看的、在等你批准的、同一組的兩個方案與統籌、一個已結束的、一個隱藏的。
List<Session> _sessions({bool lead = true}) => [
  for (final json in [
    _session('cur', {'topic': '跑一下测试，看看哪里有问题'}),
    _session('wait', {
      'topic': '把登录页的样式改一下',
      'createdAt': _ago(8),
      'approval': {'id': 'ap-1', 'tool': 'Bash', 'summary': 'npm ci', 'at': _ago(1)},
      'cli': {'state': 'waiting', 'since': _ago(1)},
      'activity': {'lastOutputAt': _ago(1)},
    }),
    _session('plan-a', {
      'topic': '登录页加上密码校验',
      'createdAt': _ago(12),
      'compare': {'id': 'cmp-1112', 'plan': 'A', 'plans': 2},
      'worktree': _worktree('plan-1112-a'),
      'cli': {'state': 'idle', 'since': _ago(2), 'workedMs': 185000},
      'activity': {'lastOutputAt': _ago(2)},
    }),
    _session('plan-b', {
      'agent': 'codex',
      'executable': 'codex',
      'topic': '登录页加上密码校验',
      'createdAt': _ago(12),
      'compare': {'id': 'cmp-1112', 'plan': 'B', 'plans': 2},
      'worktree': _worktree('plan-1112-b'),
      'cli': {'state': 'busy', 'since': _ago(2), 'workingSince': _ago(2)},
      'activity': {'lastOutputAt': _ago(0.2)},
    }),
    if (lead)
      _session('plan-lead', {
        'name': '统筹：登录页加上密码校验',
        'createdAt': _ago(12.2),
        'compare': {'id': 'cmp-1112', 'plan': '', 'plans': 2, 'lead': true, 'brief': '比较各方案'},
        'worktree': _worktree('plan-1112-lead'),
      }),
    _session('ended', {'topic': '整理一下 README', 'createdAt': _ago(90), 'status': 'exited', 'exitCode': 0, 'cli': null}),
    _session('hidden', {
      'topic': '旧的会话',
      'createdAt': _ago(200),
      'status': 'exited',
      'exitCode': 0,
      'cli': null,
      'hiddenAt': _ago(30),
    }),
  ])
    Session.fromJson(json),
];

class _Workspace extends Workspace {
  _Workspace({bool lead = true}) : super(Servers(MemoryStore())) {
    local
      ..capabilities = {'batch': true, 'history': true, 'projectEdit': true}
      ..loaded = true
      ..link = Link.online
      ..projects = [const Project(id: 'p1', name: 'web-app', path: '/srv/web-app')]
      ..sessions = _sessions(lead: lead);
  }

  final sent = <Sent>[];
  late final local = _Space(_Api(sent));

  @override
  List<ServerSpace> get spaces => [local];

  @override
  List<ServerSpace> get relays => const [];

  @override
  List<ServerSpace> get directs => const [];
}

/// 結果：打開的會話、提示的功能、管理会话、比较方案、關掉的、換過去的新執行。
class _Outcome {
  final selected = <String>[];
  final missing = <String>[];
  final managed = <String>[];
  final compared = <String>[];
  final unloaded = <String>[];
  final launched = <String>[];
  final created = <String?>[];
}

/// 手機：402×874 的畫面，左邊 340 寬的抽屜；電腦：1280×860、滑鼠操作，左邊 272 寬的會話欄。抽屜裡放自己的 Overlay：
/// 選單畫在裡面，截圖截得到。
Future<_Outcome> _show(
  WidgetTester tester,
  _Workspace workspace, {
  Brightness brightness = Brightness.light,
  bool desktop = false,
  String? activeId = 'cur',
  Prefs? prefs,
  Set<String> open = const {'cur', 'plan-b'},
}) async {
  final outcome = _Outcome();
  if (desktop) {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  } else {
    await phone(tester);
  }
  Widget sidebar() => Sidebar(
    workspace: workspace,
    activeId: activeId,
    openIds: open,
    onSelect: (session) => outcome.selected.add(session.id),
    onClose: () {},
    onNew: (project) => outcome.created.add(project?.id),
    onMissing: outcome.missing.add,
    onHidden: () => outcome.missing.add('已隐藏'),
    onManage: (session) => outcome.managed.add(session.id),
    onCompare: (session, group) => outcome.compared.add('${session.id}:$group'),
    onUnload: outcome.unloaded.add,
    onLaunched: (session) => outcome.launched.add(session.id),
    prefs: prefs,
    mobile: !desktop,
  );
  Widget panel(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 電腦：Overlay 蓋住整個畫面（右鍵的選單照網頁端可以超出會話欄），會話欄在左邊 272 寬。
    if (desktop) {
      return Overlay(
        initialEntries: [
          OverlayEntry(
            builder: (context) => Align(
              alignment: Alignment.topLeft,
              child: Container(
                width: 272 * desktopPx,
                decoration: BoxDecoration(
                  color: c.sidebarBg,
                  border: Border(right: BorderSide(color: c.sidebarBorder)),
                ),
                child: sidebar(),
              ),
            ),
          ),
        ],
      );
    }
    return Align(
      alignment: Alignment.topLeft,
      child: RepaintBoundary(
        key: const ValueKey('sidebar'),
        child: SizedBox(
          width: 340,
          child: Overlay(
            initialEntries: [
              OverlayEntry(
                builder: (context) => DecoratedBox(
                  decoration: BoxDecoration(
                    color: c.bg,
                    border: Border(right: BorderSide(color: c.border)),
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
  return outcome;
}

/// 收起會話欄（它的時鐘每秒走一次）。
Future<void> _close(WidgetTester tester) => tester.pumpWidget(const SizedBox());

Finder _label(String text) => find.bySemanticsLabel(text);

/// 最後一則寫入的請求（做完會重讀清單：GET 不算）。
Sent _lastWrite(_Workspace workspace) => workspace.sent.lastWhere((sent) => sent.method != 'GET');

Future<void> _settle(WidgetTester tester) async {
  // 跟著 Ticker 走的動畫（選單淡入、換層）第一格是起點：先走一格再走時間。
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

/// 選單裡的一項（選單畫在 Overlay 的最上面，同名的列在底下也有）。
Finder _item(String label) => _label(label).last;

void main() {
  group('长按与右键的选单', () {
    testWidgets('长按：在那一列左下打开选单，放开不算点击；手指移动了不算长按', (tester) async {
      final workspace = _Workspace();
      final outcome = await _show(tester, workspace);
      final row = _label('跑一下测试，看看哪里有问题');
      await _hold(tester, row);
      expect(outcome.selected, isEmpty);
      for (final label in ['置顶', '重命名', '管理会话…', '在这个项目新建会话', '选择多个', '结束或删除…']) {
        expect(_label(label), findsWidgets, reason: label);
      }
      // 正在看的不能「关闭」；已打开的其他会话才有。
      expect(_label('关闭（继续运行）'), findsNothing);
      // 选单的左上角在那一列左边 24、下面 2。
      final rect = tester.getRect(row);
      final menu = tester.getRect(_item('置顶'));
      expect(menu.left, closeTo(rect.left + 24 + 5, 1));
      expect(menu.top, closeTo(rect.bottom - 2 + 5, 1));
      // 点外面收起。
      await tester.tapAt(const Offset(330, 860));
      await _settle(tester);
      expect(_label('管理会话…'), findsNothing);

      // 按住之后往下移了 12（在捲动）：不算长按。
      final gesture = await tester.startGesture(tester.getCenter(row), kind: PointerDeviceKind.touch);
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.moveBy(const Offset(0, 12));
      await tester.pump(const Duration(milliseconds: 600));
      await gesture.up();
      await _settle(tester);
      expect(_label('管理会话…'), findsNothing);
      await _close(tester);
    });

    testWidgets('置顶、管理会话、在这个项目新建会话、关闭、选择多个', (tester) async {
      final workspace = _Workspace();
      final outcome = await _show(tester, workspace);
      await _hold(tester, _label('跑一下测试，看看哪里有问题'));
      await _tap(tester, _item('置顶'));
      expect([_lastWrite(workspace).method, _lastWrite(workspace).path], ['PUT', '/sessions/cur/pin']);
      expect(_label('管理会话…'), findsNothing);

      await _hold(tester, _label('跑一下测试，看看哪里有问题'));
      await _tap(tester, _item('管理会话…'));
      expect(outcome.managed, ['cur']);

      await _hold(tester, _label('跑一下测试，看看哪里有问题'));
      await _tap(tester, _item('在这个项目新建会话'));
      expect(outcome.created, ['p1']);

      // 開著的另一個會話（方案 B）：「关闭（继续运行）」只是不再保持掛載。
      await _hold(tester, _label('B Codex'));
      await _tap(tester, _item('关闭（继续运行）'));
      expect(outcome.unloaded, ['plan-b']);

      await _hold(tester, _label('跑一下测试，看看哪里有问题'));
      await _tap(tester, _item('选择多个'));
      expect(find.text('已选 1 个'), findsOneWidget);
      await _close(tester);
    });

    testWidgets('结束或删除：下一层是红字，删除先确认（0.6 秒内按不下），没做成时写原因', (tester) async {
      final workspace = _Workspace();
      workspace.local.fake.failing['cur'] = '会话正在被另一台设备删除';
      await _show(tester, workspace);
      await _hold(tester, _label('跑一下测试，看看哪里有问题'));
      await _tap(tester, _item('结束或删除…'));
      expect(find.text('结束会终止 CLI 进程；删除只移除 Tap-Code 的记录，CLI 自己的对话记录不受影响。'), findsOneWidget);
      expect(_label('结束并隐藏…'), findsOneWidget);
      expect(_label('结束进程…'), findsOneWidget);
      // 返回上一层。
      await _tap(tester, _item('返回'));
      expect(_label('结束进程…'), findsNothing);
      await _tap(tester, _item('结束或删除…'));
      await _tap(tester, _item('删除会话…'));
      expect(find.textContaining('删除「跑一下测试，看看哪里有问题」？会先结束 CLI 进程；'), findsOneWidget);
      // 剛出現的 0.6 秒內按不下。
      await tester.tap(_item('结束并删除'));
      await tester.pump();
      expect(workspace.sent.where((sent) => sent.path == '/sessions/batch'), isEmpty);
      await tester.pump(const Duration(milliseconds: 700));
      await _tap(tester, _item('结束并删除'));
      expect(_lastWrite(workspace).body, {
        'action': 'delete',
        'ids': ['cur'],
      });
      // 沒做成：原因寫在選單裡，不收起。
      expect(find.text('会话正在被另一台设备删除'), findsOneWidget);
      // 取消回到那一層。
      await _tap(tester, _item('取消'));
      expect(_label('结束进程…'), findsOneWidget);
      await _close(tester);
    });

    testWidgets('休眠（释放内存）：非破坏性释放进程内存，会话留在原项目并显示「已休眠」，可一键唤醒', (tester) async {
      final workspace = _Workspace();
      final outcome = await _show(tester, workspace, activeId: 'wait');
      await _hold(tester, _label('跑一下测试，看看哪里有问题'));
      expect(_label('休眠（释放内存）'), findsOneWidget);
      await _tap(tester, _item('休眠（释放内存）'));

      final req = _lastWrite(workspace);
      expect([req.method, req.path, req.body], [
        'POST',
        '/sessions/cur/terminate',
        {'hibernate': true},
      ]);
      expect(find.text('已休眠，释放进程内存'), findsOneWidget);
      // 休眠會話不掃入「已结束」（已結束數維持原本的 1 個），留在原專案位置並呈現平靜單行與「已休眠」標籤。
      expect(find.text('已结束 1 个'), findsOneWidget);
      expect(find.text('已休眠'), findsOneWidget);
      expect(_label('跑一下测试，看看哪里有问题'), findsOneWidget);

      // 長按休眠列顯示「唤醒会话」，點擊即可按原對話參數恢復。
      await _hold(tester, _label('跑一下测试，看看哪里有问题'));
      expect(_label('唤醒会话'), findsOneWidget);
      await _tap(tester, _item('唤醒会话'));
      final wakeReq = _lastWrite(workspace);
      expect(wakeReq.path, '/sessions');
      expect((wakeReq.body! as Map)['replaces'], 'cur');
      expect(outcome.launched, ['new-1']);
      await tester.pump(const Duration(seconds: 5));
      await _close(tester);
    });

    testWidgets('重命名：那一列换成输入框，回车保存，Esc 不改；「等你回应」那一列只换它自己', (tester) async {
      final workspace = _Workspace();
      await _show(tester, workspace);
      await _hold(tester, _label('跑一下测试，看看哪里有问题'));
      await _tap(tester, _item('重命名'));
      final field = find.byType(EditableText);
      expect(field, findsOneWidget);
      expect(tester.widget<EditableText>(field).controller.text, '跑一下测试，看看哪里有问题');
      await tester.enterText(field, '修好登录页');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _settle(tester);
      final rename = _lastWrite(workspace);
      expect(
        [rename.method, rename.path, rename.body],
        [
          'PATCH',
          '/sessions/cur',
          {'name': '修好登录页'},
        ],
      );
      expect(find.byType(EditableText), findsNothing);

      // 待處理會話不再重複顯示，僅在原專案資料夾出現一次；Esc 取消改名不寫入。
      expect(find.text('把登录页的样式改一下'), findsOneWidget);
      await _hold(tester, find.text('把登录页的样式改一下'));
      await _tap(tester, _item('重命名'));
      expect(find.byType(EditableText), findsOneWidget);
      expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '把登录页的样式改一下');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(find.byType(EditableText), findsNothing);
      expect(workspace.sent.where((sent) => sent.path == '/sessions/wait'), isEmpty);
      await _close(tester);
    });

    testWidgets('已结束的会话：恢复、隐藏（底部可以撤销）', (tester) async {
      final workspace = _Workspace();
      final outcome = await _show(tester, workspace);
      await _tap(tester, _label('展开已结束的会话'));
      await _hold(tester, _label('整理一下 README'));
      expect(_label('恢复这段对话'), findsOneWidget);
      // 已結束的只有一項危險操作（删除），排在最後，不收進下一層。
      expect(_label('删除会话…'), findsOneWidget);
      expect(_label('结束或删除…'), findsNothing);
      await _tap(tester, _item('隐藏'));
      expect(_lastWrite(workspace).body, {
        'action': 'hide',
        'ids': ['ended'],
      });
      expect(find.text('已隐藏「整理一下 README」'), findsOneWidget);
      await _tap(tester, _label('撤销'));
      expect(_lastWrite(workspace).body, {
        'action': 'unhide',
        'ids': ['ended'],
      });

      // 恢復：照 CLI 的恢復參數開新的執行、取代這一個，開好了換過去。
      workspace.local.sessions = _sessions();
      await _settle(tester);
      await _hold(tester, _label('整理一下 README'));
      await _tap(tester, _item('恢复这段对话'));
      final request = _lastWrite(workspace);
      expect(request.path, '/sessions');
      expect((request.body! as Map)['replaces'], 'ended');
      expect((request.body! as Map)['args'], ['--resume', 'conversation-ended']);
      expect(outcome.launched, ['new-1']);
      await _close(tester);
    });

    testWidgets('电脑：右键在指针旁边打开选单；滑过那一列右边浮出「⋯」', (tester) async {
      final workspace = _Workspace();
      await _show(tester, workspace, desktop: true);
      final row = _label('跑一下测试，看看哪里有问题').last;
      final at = tester.getRect(row).centerLeft + const Offset(60, 0);
      await tester.tapAt(at, buttons: kSecondaryButton, kind: PointerDeviceKind.mouse);
      await _settle(tester);
      expect(_label('管理会话…'), findsOneWidget);
      expect(tester.getRect(_item('置顶')).left, closeTo(at.dx + 5 * 14 / 13, 1.5));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(_label('管理会话…'), findsNothing);
      // 滑過：右邊浮出「⋯」，點了從它下面打開選單（同一隻滑鼠：剛才按右鍵時已經加進來了，直接移過去）。
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.moveTo(tester.getCenter(row));
      await tester.pump();
      final more = _label('「跑一下测试，看看哪里有问题」的操作');
      expect(more, findsOneWidget);
      // 選單打開後指標在遮罩上，那一列不再是滑過的（「⋯」收起來，跟網頁端一樣）：先記下按鈕的位置。
      final button = tester.getRect(more);
      await _tap(tester, more);
      expect(_label('管理会话…'), findsOneWidget);
      expect(tester.getRect(_item('置顶')).top, greaterThan(button.bottom));
      await mouse.removePointer();
      await _close(tester);
    });
  });

  group('待处理筛选', () {
    testWidgets('不重复列出等待回应的会话；点击「待处理 1」只看等待回应的会话，选择模式隐藏筛选按钮', (tester) async {
      final workspace = _Workspace();
      final outcome = await _show(tester, workspace);
      expect(find.text('待处理 1'), findsOneWidget);
      expect(find.text('把登录页的样式改一下'), findsOneWidget);
      // 開啟篩選後僅保留等待回應的會話，隱藏其他一般會話。
      await _tap(tester, _label('待处理 1'));
      expect(find.text('把登录页的样式改一下'), findsOneWidget);
      expect(find.text('跑一下测试，看看哪里有问题'), findsNothing);
      await _tap(tester, find.text('把登录页的样式改一下'));
      expect(outcome.selected, ['wait']);
      // 關閉篩選恢復全部會話。
      await _tap(tester, _label('待处理 1'));
      expect(find.text('跑一下测试，看看哪里有问题'), findsOneWidget);
      await _tap(tester, _label('选择多个会话'));
      expect(find.text('待处理 1'), findsNothing);
      await _close(tester);
    });
  });

  group('方案组', () {
    testWidgets('收成一项：组名那一列是统筹（点了打开它），箭头收起，「比较方案」；选择时整组勾选', (tester) async {
      final workspace = _Workspace();
      final outcome = await _show(tester, workspace);
      expect(find.text('登录页加上密码校验'), findsOneWidget);
      expect(find.text('2 个方案'), findsOneWidget);
      expect(find.text('统筹 · 等各方案做完'), findsOneWidget);
      expect(find.text('Claude Code'), findsOneWidget);
      expect(find.text('Codex'), findsOneWidget);
      await _tap(tester, _label('打开统筹「登录页加上密码校验」的会话（同时做的 2 个方案）'));
      expect(outcome.selected, ['plan-lead']);
      await _tap(tester, _label('比较「登录页加上密码校验」的 2 个方案'));
      expect(outcome.compared, ['plan-lead:cmp-1112']);
      await _tap(tester, _label('收起「登录页加上密码校验」的方案'));
      expect(find.text('Codex'), findsNothing);
      await _tap(tester, _label('展开「登录页加上密码校验」的方案'));
      expect(find.text('Codex'), findsOneWidget);
      // 選單裡的「比较方案」。
      await _hold(tester, _label('B Codex'));
      await _tap(tester, _item('比较方案'));
      expect(outcome.compared.last, 'plan-b:cmp-1112');
      // 選擇時組名那一列是勾選框：整組（兩個方案與統籌）選或不選。
      await _tap(tester, _label('选择多个会话'));
      await _tap(tester, _label('选择「登录页加上密码校验」的 2 个方案与统筹'));
      expect(find.text('已选 3 个'), findsOneWidget);
      await _close(tester);
    });

    testWidgets('电脑：组名那一列按右键是统筹的选单（没有重命名）', (tester) async {
      final workspace = _Workspace();
      await _show(tester, workspace, desktop: true);
      final head = _label('打开统筹「登录页加上密码校验」的会话（同时做的 2 个方案）');
      await tester.tapAt(tester.getCenter(head), buttons: kSecondaryButton, kind: PointerDeviceKind.mouse);
      await _settle(tester);
      expect(_label('管理会话…'), findsOneWidget);
      expect(_label('重命名'), findsNothing);
      expect(_label('比较方案'), findsOneWidget);
      expect(_label('合并回 main…'), findsOneWidget);
      await _close(tester);
    });
  });

  group('接着之前的对话', () {
    testWidgets('预设收着（写有几段），点了展开、记在偏好；点一段接着做', (tester) async {
      final workspace = _Workspace();
      // 示範過往右滑了（第一次打開時最上面那一列會往右露一下，見 sidebar_rest_test.dart）。
      final prefs = Prefs.memory({'swipeHinted': true});
      final outcome = await _show(tester, workspace, prefs: prefs);
      await tester.pump(const Duration(milliseconds: 100));
      expect(_label('接着之前的对话 3'), findsOneWidget);
      expect(find.text('修好构建脚本'), findsNothing);
      await _tap(tester, _label('接着之前的对话 3'));
      expect(prefs.recentOpen, isTrue);
      expect(find.text('修好构建脚本'), findsOneWidget);
      // 第二行：項目的名稱；不是項目時寫目錄的最後一段。
      expect(find.text('other-tool'), findsOneWidget);
      await _tap(tester, _label('修好构建脚本'));
      final request = _lastWrite(workspace);
      expect(request.path, '/sessions');
      expect(request.body, {
        'projectId': 'p1',
        'agent': 'claude',
        'args': ['--resume', 'h-1'],
      });
      expect(outcome.launched, ['new-1']);
      await _close(tester);
    });

    testWidgets('开不成时在上方提示原因（跟網頁端一樣）', (tester) async {
      final workspace = _Workspace();
      workspace.local.fake.createError = '项目目录不存在';
      final outcome = await _show(tester, workspace, prefs: Prefs.memory({'swipeHinted': true}));
      await tester.pump(const Duration(milliseconds: 100));
      await _tap(tester, _label('接着之前的对话 3'));
      await _tap(tester, _label('修好构建脚本'));
      await tester.pump();
      expect(find.text('无法打开这段对话：项目目录不存在'), findsOneWidget);
      expect(outcome.launched, isEmpty);
      await tester.pump(const Duration(seconds: 7));
      await _close(tester);
    });
  });

  group('资料夹的「⋯」', () {
    testWidgets('从历史对话继续、重命名项目（标题换成输入框）、移除项目（先确认）', (tester) async {
      final workspace = _Workspace();
      final outcome = await _show(tester, workspace);
      await _tap(tester, _label('web-app 的更多操作'));
      expect(_label('从 CLI 的历史对话继续'), findsOneWidget);
      await _tap(tester, _item('重命名项目'));
      final field = find.byType(EditableText);
      expect(tester.widget<EditableText>(field).controller.text, 'web-app');
      await tester.enterText(field, 'web-app-2');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _settle(tester);
      final rename = workspace.sent.firstWhere((sent) => sent.method == 'PATCH');
      expect(
        [rename.path, rename.body],
        [
          '/projects/p1',
          {'name': 'web-app-2'},
        ],
      );
      await _tap(tester, _label('web-app 的更多操作'));
      await _tap(tester, _item('移除项目…'));
      expect(find.textContaining('移除项目「web-app」？它的 7 个会话（含已隐藏的 1 个）会从 Tap-Code 删除，其中 5 个正在运行'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 700));
      await _tap(tester, _item('结束并移除'));
      expect(workspace.sent.any((sent) => sent.method == 'DELETE' && sent.path == '/projects/p1'), isTrue);
      expect(outcome.missing, isEmpty);
      await _close(tester);
    });
  });

  group('截图', () {
    for (final brightness in lightOnly) {
      testWidgets('等你回应、方案组、已结束、接着之前的对话、已隐藏（${brightness.name}）', (tester) async {
        await _show(tester, _Workspace(), brightness: brightness);
        await tester.pump(const Duration(milliseconds: 100));
        await expectLater(
          find.byKey(const ValueKey('sidebar')),
          matchesGoldenFile('goldens/sidebar_nav_${brightness.name}.png'),
        );
        await _close(tester);
      });

      testWidgets('长按的选单（${brightness.name}）', (tester) async {
        await _show(tester, _Workspace(), brightness: brightness);
        await _hold(tester, _label('跑一下测试，看看哪里有问题'));
        await expectLater(
          find.byKey(const ValueKey('sidebar')),
          matchesGoldenFile('goldens/sidebar_menu_${brightness.name}.png'),
        );
        await _close(tester);
      });

      testWidgets('删除前的确认（${brightness.name}）', (tester) async {
        await _show(tester, _Workspace(), brightness: brightness);
        await _hold(tester, _label('跑一下测试，看看哪里有问题'));
        await _tap(tester, _item('结束或删除…'));
        await _tap(tester, _item('删除会话…'));
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pump(const Duration(milliseconds: 300));
        await expectLater(
          find.byKey(const ValueKey('sidebar')),
          matchesGoldenFile('goldens/sidebar_menu_delete_${brightness.name}.png'),
        );
        await _close(tester);
      });
    }

    testWidgets('结束或删除那一层', (tester) async {
      await _show(tester, _Workspace());
      await _hold(tester, _label('跑一下测试，看看哪里有问题'));
      await _tap(tester, _item('结束或删除…'));
      await expectLater(
        find.byKey(const ValueKey('sidebar')),
        matchesGoldenFile('goldens/sidebar_menu_level_light.png'),
      );
      await _close(tester);
    });

    testWidgets('重命名、接着之前的对话展开', (tester) async {
      // 示範過往右滑了：截圖裡最上面那一列不往右露。
      await _show(tester, _Workspace(), prefs: Prefs.memory({'recentOpen': true, 'swipeHinted': true}));
      await _hold(tester, _label('跑一下测试，看看哪里有问题'));
      await _tap(tester, _item('重命名'));
      await expectLater(find.byKey(const ValueKey('sidebar')), matchesGoldenFile('goldens/sidebar_rename_light.png'));
      await _close(tester);
    });

    testWidgets('方案组收起、选择', (tester) async {
      await _show(tester, _Workspace());
      await _tap(tester, _label('收起「登录页加上密码校验」的方案'));
      await expectLater(
        find.byKey(const ValueKey('sidebar')),
        matchesGoldenFile('goldens/sidebar_plans_fold_light.png'),
      );
      await _tap(tester, _label('展开「登录页加上密码校验」的方案'));
      await _tap(tester, _label('选择多个会话'));
      await expectLater(
        find.byKey(const ValueKey('sidebar')),
        matchesGoldenFile('goldens/sidebar_plans_select_light.png'),
      );
      await _close(tester);
    });

    testWidgets('电脑：右键的选单与滑过的「⋯」', (tester) async {
      await _show(tester, _Workspace(), desktop: true, prefs: Prefs.memory({'recentOpen': true}));
      final row = _label('跑一下测试，看看哪里有问题').last;
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(row));
      await tester.pump();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/sidebar_hover_desktop_light.png'));
      // 右鍵（同一隻滑鼠：先拿掉滑過的那一個，再按）。
      await mouse.removePointer();
      await tester.tapAt(
        tester.getRect(row).centerLeft + const Offset(60, 0),
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await _settle(tester);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/sidebar_menu_desktop_light.png'));
      await _close(tester);
    });
  });
}
