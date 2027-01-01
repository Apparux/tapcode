// 團隊資料拆成常用與需要時才讀的兩部分（state/teams.dart、state/team_task_pages.dart）：只讀有變動的任務、已結束的任務一頁一頁讀、
// 角色說明讀到之前不可編輯也不可保存；連舊的執行內核時照舊用完整的一份。

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/team/team_inspector.dart';
import 'package:tap_code/pages/team/team_member_detail.dart' show TeamMemberRolePromptEditor;
import 'package:tap_code/state/teams.dart';
import 'package:tap_code/ui/controls.dart';

import 'pages_fakes.dart';
import 'test_now.dart';

/// 可以讓已結束任務的分頁晚一點才回（量讀取前後的位置）。
class _GateApi extends PagesApi {
  _GateApi(super.routes);

  Completer<void>? gate;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (Uri.parse(path).path.endsWith('/tasks')) await gate?.future;
    return super.get<T>(path, wait: wait);
  }
}

/// 照 server/src/teams/detail.rs 的規則回資料的假執行內核；[slim] 是 false 時當成舊的（不認得新的參數，一律回完整內容）。
class _Kernel {
  _Kernel({this.slim = true}) {
    api = _GateApi({
      'GET /teams/t1': (uri, _) => detail(uri.queryParameters),
      'GET /teams/t1/tasks': (uri, _) => page(uri.queryParameters),
      'GET /teams/t1/members/s_be': (_, _) => failRole ?? {'sessionId': 's_be', 'rolePrompt': role},
      'PATCH /teams/t1/members/s_be': (_, body) {
        role = (body! as Map)['rolePrompt'] as String;
        revision++;
        return summary(slim: false);
      },
    });
    space = PagesSpace(api)..teams = [TeamSummary.fromJson(summary(slim: slim))];
  }

  final bool slim;
  late final _GateApi api;
  late final PagesSpace space;

  /// 換掉就是重新啟動過：舊的標記不再認得。
  var boot = 'aaaa';
  var revision = 1;
  final tasks = <String, Map<String, Object?>>{};
  final events = <Map<String, Object?>>[];
  var batches = <Map<String, Object?>>[];
  String? role = '负责后端接口\n第二行说明';
  ApiError? failRole;
  ApiError? failPage;

  static bool ended(Map<String, Object?> task) => task['status'] == 'done' || task['status'] == 'cancelled';

  void put(int n, String status, {String? batch, String? title, String who = 's_be'}) {
    tasks['id$n'] = {
      'id': 'id$n',
      'teamId': 't1',
      'code': 'T$n',
      'title': title ?? '任务 $n',
      'status': status,
      'assigneeSessionId': who,
      'createdAt': testNow - 1000000 + n,
      'updatedAt': testNow - 1000000 + ++revision,
      'batchId': ?batch,
    };
  }

  void event(String kind, {String? task}) => events.add({
    'seq': events.length + 1,
    'teamId': 't1',
    'kind': kind,
    'sessionId': 's_be',
    'taskId': ?task,
    'createdAt': testNow,
    'payload': {'text': '第 ${events.length + 1} 条'},
  });

  /// 改一項任務並寫一則事件；[push] 時把新的摘要推給頁面。
  void change(int n, String status, {bool push = true, String? batch}) {
    put(n, status, batch: batch ?? tasks['id$n']?['batchId'] as String?, title: tasks['id$n']?['title'] as String?);
    event('task_$status', task: 'id$n');
    if (push) this.push();
  }

  void push() => space.putTeam(TeamSummary.fromJson(summary(slim: slim)));

  Map<String, Object?> summary({required bool slim}) => {
    'id': 't1',
    'name': '登录组',
    'projectId': 'p1',
    'status': 'active',
    'revision': revision,
    'lastSeq': events.length,
    'batches': [
      for (final batch in batches)
        if (batch['status'] == 'running') batch,
    ],
    'stats': {
      'totalTasks': tasks.values.where((task) => task['status'] != 'cancelled').length,
      'doneTasks': tasks.values.where((task) => task['status'] == 'done').length,
    },
    'members': [
      {'sessionId': 's_lead', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'status': 'running'},
      {
        'sessionId': 's_be',
        'displayName': '后端开发',
        'role': 'member',
        'agent': 'codex',
        'status': 'running',
        if (slim) ...{
          'rolePromptOmitted': true,
          'rolePromptPreview': role?.split('\n').first,
          'rolePromptRev': role == null ? null : 'rev-${role.hashCode}',
        } else
          'rolePrompt': role,
      },
    ],
  };

  Map<String, Object?> _ref(Map<String, Object?> task) => {
    for (final key in ['id', 'code', 'title', 'status', 'assigneeSessionId', 'createdAt', 'updatedAt']) key: task[key],
  };

  Map<String, Object?> detail(Map<String, String> query) {
    final after = int.parse(query['afterSeq'] ?? '0');
    final page = [
      for (final event in events)
        if ((event['seq']! as int) > after) event,
    ];
    if (!slim || query['slim'] != '1') {
      return {
        ...summary(slim: false),
        'tasks': [...tasks.values],
        'events': page,
        'batches': batches,
      };
    }
    final open = [
      for (final task in tasks.values)
        if (!ended(task)) task,
    ];
    final known = query['tasksRev'] ?? '';
    final delta = known.startsWith('$boot-');
    final before = {
      if (delta)
        for (final part in known.substring(5).split(','))
          if (part.isNotEmpty) part.split('.').first: part.split('.').last,
    };
    bool same(Map<String, Object?> task) => before[task['code']] == '${task['updatedAt']}';
    return {
      ...summary(slim: true),
      'slim': true,
      'tasksDelta': delta,
      'tasksRev': '$boot-${[for (final task in open) '${task['code']}.${task['updatedAt']}'].join(',')}',
      'taskIds': [for (final task in open) task['id']],
      'tasks': [
        for (final task in open)
          if (!delta || !same(task)) task,
      ],
      'taskRefs': [
        for (final task in tasks.values)
          if (ended(task) && (before.containsKey(task['code']) || page.any((event) => event['taskId'] == task['id'])))
            _ref(task),
      ],
      'endedCounts': {
        'done': tasks.values.where((task) => task['status'] == 'done').length,
        'cancelled': tasks.values.where((task) => task['status'] == 'cancelled').length,
      },
      'batchTasks': {
        for (final batch in batches)
          if (batch['status'] == 'running')
            '${batch['id']}': {
              'done': tasks.values.where((t) => t['batchId'] == batch['id'] && t['status'] == 'done').length,
              'total': tasks.values.where((t) => t['batchId'] == batch['id'] && t['status'] != 'cancelled').length,
            },
      },
      'events': page,
    };
  }

  Object page(Map<String, String> query) {
    if (failPage case final failure?) return failure;
    final running = {
      for (final batch in batches)
        if (batch['status'] == 'running') batch['id'],
    };
    final found = [
      for (final task in tasks.values.toList().reversed)
        if (ended(task) &&
            (query['status'] == null || task['status'] == query['status']) &&
            (query['batch'] == null || task['batchId'] == query['batch']) &&
            (query['openBatches'] != 'exclude' || !running.contains(task['batchId'])) &&
            (query['q'] == null ||
                '${task['code']} ${task['title']}'.toLowerCase().contains(query['q']!.toLowerCase())))
          task,
    ]..sort((a, b) => (b['createdAt']! as int).compareTo(a['createdAt']! as int));
    final before = int.tryParse(query['before'] ?? '');
    final rest = [
      for (final task in found)
        if (before == null || (task['createdAt']! as int) < before) task,
    ];
    final limit = int.parse(query['limit'] ?? '50');
    final shown = rest.take(limit).toList();
    return {
      'tasks': shown,
      'batches': [
        for (final batch in batches)
          if (shown.any((task) => task['batchId'] == batch['id'])) batch,
      ],
      'total': found.length,
      'next': rest.length > limit ? '${shown.last['createdAt']}' : null,
    };
  }

  /// 讀過的路徑（含查詢）。
  List<String> reads([String path = '/teams/t1']) => [for (final sent in api.sent('GET', path)) sent.$2];
}

TeamController _controller(_Kernel kernel) {
  final controller = TeamController(space: kernel.space, teamId: 't1');
  addTearDown(controller.dispose);
  return controller;
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 5));

/// 右側欄（跟著控制器重建，寬 360）。
Widget _inspector(
  TeamController controller, {
  TeamInspectorTab tab = TeamInspectorTab.tasks,
  ValueChanged<String>? onOpen,
}) => pagesApp(
  Align(
    alignment: Alignment.topLeft,
    child: SizedBox(
      width: 360,
      height: 700,
      child: ListenableBuilder(
        listenable: controller,
        builder: (_, _) => TeamInspector(
          controller: controller,
          summary: controller.summary!,
          tasks: controller.tasks,
          tab: tab,
          quota: const [],
          changes: null,
          changesError: null,
          loadingChanges: false,
          merging: false,
          wakingMembers: const {},
          taskActions: const {},
          canCancel: false,
          onOpenTask: onOpen,
          onClose: () {},
          onOpenSession: (_) {},
          onWakeMember: (_, {bool openAfter = false}) {},
          onRemoveMember: (_) {},
          onAddMember: () {},
          onLoadChanges: () {},
          onMergeBranches: (_, _) {},
          onStopTask: (_) {},
          onRetryTask: (_) {},
          onCancelTask: (_) {},
        ),
      ),
    ),
  ),
  Brightness.light,
);

final _list = find.byWidgetPredicate((widget) => widget is Scrollable && widget.axisDirection == AxisDirection.down);

void main() {
  test('增量读取：只换有变动的任务，刚结束的移出并保留名称，时间线提到的旧任务有对照', () async {
    final kernel = _Kernel();
    for (var n = 1; n <= 5; n++) {
      kernel.put(n, 'done');
    }
    kernel
      ..put(6, 'running')
      ..put(7, 'pending')
      ..event('member_update', task: 'id2');
    final controller = _controller(kernel);
    await _settle();
    expect(kernel.reads(), ['/teams/t1?slim=1']);
    expect(controller.pagedHistory, isTrue);
    expect([for (final task in controller.openTasks) task.code], ['T6', 'T7']);
    // 手上只有未結束的與時間線提到的那一項。
    expect([for (final task in controller.tasks) task.code], ['T2', 'T6', 'T7']);
    expect(teamTaskProgress(controller.summary!.stats), (done: 5, total: 7));
    final kept = controller.openTasks.last;

    kernel.change(6, 'done');
    await _settle();
    expect(kernel.reads().last, startsWith('/teams/t1?afterSeq=1&slim=1&tasksRev=aaaa-'));
    expect([for (final task in controller.openTasks) task.code], ['T7']);
    expect(identical(controller.openTasks.single, kept), isTrue, reason: '没有变动的不重建');
    final done = controller.tasks.singleWhere((task) => task.code == 'T6');
    expect((done.title, done.status, done.assigneeSessionId), ('任务 6', 'done', 's_be'));
    expect(controller.taskCounts!.done, 6);

    // 重新打開：回到未結束的清單，不留兩份。
    kernel.change(6, 'running');
    await _settle();
    expect([for (final task in controller.openTasks) task.code], ['T6', 'T7']);
    expect(controller.tasks.where((task) => task.code == 'T6').single.status, 'running');
  });

  test('执行内核重启后回全量：整份取代，不留已不存在的任务', () async {
    final kernel = _Kernel()
      ..put(1, 'running')
      ..put(2, 'running')
      ..event('note');
    final controller = _controller(kernel);
    await _settle();
    kernel
      ..boot = 'bbbb'
      ..tasks.remove('id1')
      ..change(2, 'blocked');
    await _settle();
    expect([for (final task in controller.openTasks) (task.code, task.status)], [('T2', 'blocked')]);
    expect(controller.taskCounts!.delta, isFalse);
  });

  test('增量里有手上没有的任务时，不带标记重读一次全部未结束的任务', () async {
    final kernel = _Kernel()
      ..put(1, 'running')
      ..event('note');
    var broken = true;
    final normal = kernel.api.routes['GET /teams/t1']!;
    kernel.api.routes['GET /teams/t1'] = (uri, body) {
      final reply = normal(uri, body)! as Map<String, Object?>;
      if (!broken || !uri.queryParameters.containsKey('tasksRev')) return reply;
      broken = false;
      return {...reply, 'tasks': const <Object>[]};
    };
    final controller = _controller(kernel);
    await _settle();
    kernel
      ..put(2, 'pending')
      ..event('task_assigned', task: 'id2')
      ..push();
    await _settle();
    expect([for (final task in controller.openTasks) task.code], ['T1', 'T2']);
    expect(kernel.reads().last, '/teams/t1?afterSeq=1&slim=1');
  });

  test('读取途中收到推送：这次已读到的不再重读，没读到的只再读一次', () async {
    final kernel = _Kernel()
      ..put(1, 'running')
      ..event('note');
    final controller = _controller(kernel);
    // 打開時的讀取還沒回來，推送的序號跟即將讀到的一樣。
    kernel.push();
    await _settle();
    expect(kernel.reads(), hasLength(1));

    // 同一刻連續三筆變動：第一筆讀取後，後兩筆合成一次。
    kernel
      ..change(1, 'blocked')
      ..change(1, 'running')
      ..change(1, 'waiting_approval');
    await _settle();
    expect(kernel.reads().length, lessThanOrEqualTo(3));
    expect(controller.openTasks.single.status, 'waiting_approval');
    expect(controller.events, hasLength(4));

    // 沒有變動的推送（其他團隊、會話狀態）不讀。
    final before = kernel.reads().length;
    kernel.push();
    await _settle();
    expect(kernel.reads(), hasLength(before));
  });

  test('连旧的执行内核：任务照完整的一份，角色说明取自摘要，不读新的接口', () async {
    final kernel = _Kernel(slim: false)
      ..put(1, 'done')
      ..put(2, 'cancelled')
      ..put(3, 'running')
      ..event('note');
    final controller = _controller(kernel);
    await _settle();
    expect(controller.pagedHistory, isFalse);
    expect(controller.taskCounts, isNull);
    expect([for (final task in controller.tasks) task.code], ['T1', 'T2', 'T3']);
    expect([for (final task in controller.openTasks) task.code], ['T3']);
    expect(await controller.loadRolePrompt('s_be'), kernel.role);
    expect(kernel.reads('/teams/t1/members/s_be'), isEmpty);
    kernel.change(3, 'done');
    await _settle();
    expect([for (final task in controller.tasks) task.status], ['done', 'cancelled', 'done']);
  });

  group('任务清单', () {
    _Kernel many() {
      final kernel = _Kernel()
        ..batches = [
          {'id': 'B1', 'title': '登录改版', 'status': 'merged', 'mergedCommit': 'abcdef1234', 'startedAt': 1, 'endedAt': 2},
          {'id': 'B2', 'title': '设置页', 'status': 'running', 'startedAt': 3},
        ];
      for (var n = 1; n <= 120; n++) {
        kernel.put(n, 'done', batch: 'B1');
      }
      return kernel
        ..put(121, 'cancelled')
        ..put(122, 'done', batch: 'B2')
        ..put(123, 'running', batch: 'B2')
        ..event('note');
    }

    testWidgets('历史任务收起时不读取，展开后读第一页，滚动到底才读下一页，位置不变', (tester) async {
      final kernel = many();
      final controller = _controller(kernel);
      String? opened;
      await tester.pumpWidget(_inspector(controller, onOpen: (id) => opened = id));
      await tester.pumpAndSettle();
      expect(find.text('当前任务 (121/122)'), findsOneWidget);
      expect(find.text('本批 B2 已完成 1/2'), findsOneWidget);
      expect(find.text('已取消 (1)'), findsOneWidget);
      expect(find.text('历史任务 (120)'), findsOneWidget);
      expect(kernel.reads('/teams/t1/tasks'), isEmpty);

      await tester.tap(find.text('历史任务 (120)'));
      await tester.pumpAndSettle();
      expect(kernel.reads('/teams/t1/tasks'), ['/teams/t1/tasks?status=done&openBatches=exclude']);
      expect(find.text('任务 120'), findsOneWidget);
      expect(find.text('后端开发 · 已完成 · 登录改版 · 已合入 abcdef1'), findsWidgets);
      await tester.tap(find.text('任务 120'));
      expect(opened, 'id120');
      expect(controller.tasks.any((task) => task.id == 'id120'), isTrue, reason: '读过的历史任务能按编号找到');

      // 捲到第一頁的最後一項：接著讀第二頁，畫面上的那一列位置不變。
      final gate = kernel.api.gate = Completer<void>();
      await tester.scrollUntilVisible(find.text('正在加载…'), 400, scrollable: _list.first);
      await tester.pumpAndSettle();
      final at = tester.getTopLeft(find.text('任务 71')).dy;
      gate.complete();
      kernel.api.gate = null;
      await tester.pumpAndSettle();
      expect(kernel.reads('/teams/t1/tasks'), hasLength(2));
      expect(find.text('任务 70'), findsOneWidget);
      expect(tester.getTopLeft(find.text('任务 71')).dy, at);
      await tester.scrollUntilVisible(find.text('任务 1'), 600, scrollable: _list.first);
      await tester.pumpAndSettle();
      expect(kernel.reads('/teams/t1/tasks'), hasLength(3));
      expect(find.text('正在加载…'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('展开着的历史任务：任务刚结束时重读并列入，重新打开时移出', (tester) async {
      final kernel = many()..change(123, 'running', push: false, batch: 'B1');
      final controller = _controller(kernel);
      await tester.pumpWidget(_inspector(controller));
      await tester.pumpAndSettle();
      await tester.tap(find.text('历史任务 (120)'));
      await tester.pumpAndSettle();
      expect(find.text('任务 123'), findsOneWidget);
      kernel.change(123, 'done');
      await tester.pumpAndSettle();
      expect(find.text('历史任务 (121)'), findsOneWidget);
      expect(find.text('任务 123'), findsOneWidget);
      expect(find.textContaining('进行中'), findsNothing);
      kernel.change(120, 'running');
      await tester.pumpAndSettle();
      expect(find.text('历史任务 (120)'), findsOneWidget);
      expect(find.text('任务 120'), findsOneWidget);
      expect(find.text('进行中 (1)'), findsOneWidget);
    });

    testWidgets('读取失败时写出原因，重试后继续', (tester) async {
      final kernel = many()..failPage = const ApiError('执行内核正忙', 503);
      final controller = _controller(kernel);
      await tester.pumpWidget(_inspector(controller));
      await tester.pumpAndSettle();
      await tester.tap(find.text('已取消 (1)'));
      await tester.pumpAndSettle();
      expect(find.text('执行内核正忙'), findsOneWidget);
      expect(kernel.reads('/teams/t1/tasks'), hasLength(1), reason: '失败后不自动重试');
      kernel.failPage = null;
      await tester.tap(find.widgetWithText(TapButton, '重试').last);
      await tester.pumpAndSettle();
      expect(find.text('执行内核正忙'), findsNothing);
      expect(find.text('任务 121'), findsOneWidget);
    });

    testWidgets('搜索：未结束的立即比对，已结束的停顿后查询一次，数量合计', (tester) async {
      final kernel = many()..put(5, 'done', batch: 'B1', title: '登录接口的旧任务');
      kernel.put(124, 'running', title: '登录接口');
      final controller = _controller(kernel);
      await tester.pumpWidget(_inspector(controller));
      await tester.pumpAndSettle();
      final field = find.byType(EditableText);
      for (final text in ['登', '登录', '登录接口']) {
        await tester.enterText(field, text);
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('登录接口'), findsWidgets);
      expect(find.text('搜索结果'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(kernel.reads('/teams/t1/tasks'), hasLength(1));
      expect(find.text('搜索结果 (2)'), findsOneWidget);
      expect(find.text('登录接口的旧任务'), findsOneWidget);
      await tester.enterText(field, '不存在');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的任务'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('清除搜索'));
      await tester.pumpAndSettle();
      expect(find.text('历史任务 (120)'), findsOneWidget);
    });
  });

  group('角色说明', () {
    TapButton button(WidgetTester tester, String label) => tester.widget(find.widgetWithText(TapButton, label));
    final field = find.descendant(of: find.byType(TeamMemberRolePromptEditor), matching: find.byType(EditableText));

    Future<TeamController> open(WidgetTester tester, _Kernel kernel) async {
      final controller = _controller(kernel);
      await tester.pumpWidget(
        pagesApp(
          ListenableBuilder(
            listenable: controller,
            builder: (_, _) => TeamMemberRolePromptEditor(
              member: controller.summary!.memberBySession('s_be')!,
              loadLatest: () => controller.loadRolePrompt('s_be'),
              onSave: (text) => controller.updateRolePrompt('s_be', text),
            ),
          ),
          Brightness.light,
        ),
      );
      return controller;
    }

    testWidgets('读到全文之前不可编辑、不可保存；读取失败时写出原因，重试后可编辑', (tester) async {
      final kernel = _Kernel()..failRole = const ApiError('执行内核正忙', 503);
      await open(tester, kernel);
      expect(find.text('正在读取角色说明…'), findsOneWidget);
      expect(field, findsNothing);
      expect(button(tester, '保存').onPressed, isNull);
      await tester.pumpAndSettle();
      expect(find.text('读取失败：执行内核正忙'), findsOneWidget);
      expect(field, findsNothing);
      expect(button(tester, '保存').onPressed, isNull);

      kernel.failRole = null;
      await tester.tap(find.widgetWithText(TapButton, '重试'));
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(field).controller.text, kernel.role);
      expect(button(tester, '保存').onPressed, isNull, reason: '没有修改');
      await tester.enterText(field, '${kernel.role}\n第三行');
      await tester.pump();
      await tester.tap(find.widgetWithText(TapButton, '保存'));
      await tester.pumpAndSettle();
      expect(kernel.role, '负责后端接口\n第二行说明\n第三行');
      expect(find.text('已保存'), findsOneWidget);
      expect(find.text('角色说明已在其他位置更改'), findsNothing);
    });

    testWidgets('回应里没有角色说明这一栏：当成读取失败，不当成空白', (tester) async {
      final kernel = _Kernel();
      kernel.api.routes['GET /teams/t1/members/s_be'] = (_, _) => {'sessionId': 's_be'};
      await open(tester, kernel);
      await tester.pumpAndSettle();
      expect(find.textContaining('读取失败'), findsOneWidget);
      expect(field, findsNothing);
      expect(button(tester, '保存').onPressed, isNull);
    });

    testWidgets('别处改过：没有修改时换成新的，正在编辑时提示冲突；保存前读不到最新内容就不保存', (tester) async {
      final kernel = _Kernel();
      await open(tester, kernel);
      await tester.pumpAndSettle();
      kernel
        ..role = '别处改过的说明'
        ..revision += 1
        ..push();
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(field).controller.text, '别处改过的说明');

      await tester.enterText(field, '本地草稿');
      await tester.pump();
      kernel.failRole = const ApiError('执行内核正忙', 503);
      await tester.tap(find.widgetWithText(TapButton, '保存'));
      await tester.pumpAndSettle();
      expect(find.text('保存失败：执行内核正忙'), findsOneWidget);
      expect(kernel.role, '别处改过的说明');

      // 摘要還沒推來、別處又改了：保存前讀到的不同，不送出。
      kernel
        ..failRole = null
        ..role = '又改了一次';
      await tester.tap(find.widgetWithText(TapButton, '保存'));
      await tester.pumpAndSettle();
      expect(find.text('角色说明已在其他位置更改'), findsOneWidget);
      expect(kernel.api.requests.where((sent) => sent.$1 == 'PATCH'), isEmpty);
      await tester.tap(find.widgetWithText(TapButton, '加载最新内容'));
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(field).controller.text, '又改了一次');
    });

    testWidgets('成员清单预览写摘要里的第一行，没有设置时写「未设置角色说明」', (tester) async {
      final kernel = _Kernel();
      final controller = _controller(kernel);
      await tester.pumpWidget(_inspector(controller, tab: TeamInspectorTab.members));
      await tester.pumpAndSettle();
      expect(find.text('负责后端接口'), findsOneWidget);
      expect(kernel.reads('/teams/t1/members/s_be'), isEmpty, reason: '打开成员详情时才读');
      kernel
        ..role = null
        ..revision += 1
        ..push();
      await tester.pumpAndSettle();
      expect(find.text('未设置角色说明'), findsOneWidget);
    });
  });
}
