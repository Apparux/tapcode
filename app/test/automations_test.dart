// 「定时任务」（lib/pages/automations_page.dart）：截圖跟網頁端量的 automations 情境比（app/tool/spec/pages.mjs，同一份
// 資料：兩個任務、收件箱三次跑出來的與一次已歸檔的；時間固定在 2026/11/12 10:30），立即运行、開關、改了就存、刪除、新建、
// 歸檔照假的後端收到的請求比。「几点」點了浮出時間滾輪（lib/ui/time_field.dart），收起才存。
import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoDatePicker;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/automations_page.dart';
import 'package:tap_code/ui/controls.dart' show LabeledField;

import 'golden_tones.dart';
import 'pages_fakes.dart';

final _now = DateTime(2026, 11, 12, 10, 30);
int _day(int d, int h, [int m = 0]) => DateTime(2026, 11, d, h, m).millisecondsSinceEpoch;

Map<String, Object?> _a1() => {
  'id': 'a1',
  'name': '每天早上巡检',
  'projectId': 'p1',
  'agent': 'claude',
  'prompt': '跑一遍全部测试和预览，有失败的找出原因并修好，最后写一段总结',
  'args': ['--permission-mode', 'auto'],
  'start': {'mode': 'auto'},
  'schedule': {
    'kind': 'weekly',
    'days': [1, 2, 3, 4, 5],
    'time': '09:00',
  },
  'timeZone': 'Asia/Singapore',
  'worktree': true,
  'quiet': true,
  'enabled': true,
  'createdAt': _day(1, 9),
  'updatedAt': _day(1, 9),
  'lastRunAt': _day(12, 9),
  'nextRunAt': _day(13, 9),
};

Map<String, Object?> _a2() => {
  'id': 'a2',
  'name': '依赖更新检查',
  'projectId': 'p1',
  'agent': 'codex',
  'prompt': '检查依赖有没有安全更新',
  'args': <String>[],
  'start': {'mode': 'read-only'},
  'schedule': {'kind': 'interval', 'hours': 6},
  'timeZone': 'Asia/Singapore',
  'worktree': false,
  'quiet': true,
  'enabled': false,
  'createdAt': _day(2, 9),
  'updatedAt': _day(2, 9),
  'lastRunAt': _day(11, 21),
  'lastError': '项目目录不在了',
};

Session _run(String id, Map<String, Object?> fields) => pagesSession(id, {
  'automation': 'a1',
  'topic': null,
  'agentSessionId': 'conversation-$id',
  'cli': {
    'state': 'idle',
    'since': _day(12, 9, 20),
    'workedMs': 1200000,
    'step': {'text': '发现两个失败的测试，已经修好'},
  },
  'activity': {'lastOutputAt': _day(12, 9, 20)},
  'seenAt': _day(12, 9),
  ...fields,
});

List<Session> runs() => [
  pagesSession('s1'),
  _run('run-today', {
    'createdAt': _day(12, 9),
    'worktree': {
      'name': 'auto-1112-a1',
      'path': '/var/tmp/tap-preview/flutter-pages/p/.tap-code/worktrees/auto-1112-a1',
      'branch': 'tap/auto-1112-a1',
      'base': 'main',
      'baseCommit': 'abc1234',
    },
  }),
  _run('run-busy', {
    'automation': 'a2',
    'createdAt': _day(12, 10, 20),
    'cli': {'state': 'busy', 'since': _day(12, 10, 25), 'workingSince': _day(12, 10, 21)},
  }),
  _run('run-seen', {'createdAt': _day(11, 9), 'seenAt': _day(11, 12), 'status': 'exited'}),
  _run('run-gone', {'createdAt': _day(10, 9), 'hiddenAt': _day(10, 10), 'status': 'exited'}),
];

PagesApi autoApi({List<Map<String, Object?>>? automations, Object? run}) {
  final list = automations ?? [_a1(), _a2()];
  // 改過的記著（後面再存時照改過的回）。
  final store = {for (final item in list) item['id']! as String: item};
  Map<String, Object?> patch(String id, Object? body) =>
      store[id] = {...?store[id], ...(body! as Map).cast<String, Object?>()};
  return PagesApi({
    'GET /automations': (uri, body) => {'automations': list},
    'GET /projects/p1/worktree/bases': (uri, body) => {
      'repo': true,
      'commits': true,
      'branch': 'main',
      'branches': ['main'],
    },
    'GET /sessions/run-today/worktree/changes': (uri, body) => {
      'base': 'main',
      'commits': 1,
      'truncated': false,
      'files': [
        {'path': 'src/a.ts', 'status': 'modified', 'added': 14, 'removed': 3},
        {'path': 'src/a.test.ts', 'status': 'modified', 'added': 20, 'removed': 0},
      ],
    },
    'POST /automations/a1/run': (uri, body) => run ?? pagesSession('run-new').raw,
    'POST /automations/a2/run': (uri, body) => run ?? pagesSession('run-new').raw,
    'PATCH /automations/a1': (uri, body) => patch('a1', body),
    'PATCH /automations/a2': (uri, body) => patch('a2', body),
    'DELETE /automations/a1': (uri, body) => {'deleted': true},
    'POST /automations': (uri, body) => {
      ...(body! as Map).cast<String, Object?>(),
      'id': 'a3',
      'createdAt': 1,
      'updatedAt': 1,
      'nextRunAt': _day(13, 9),
    },
    'POST /sessions/batch': (uri, body) => {'done': (body! as Map)['ids'], 'failed': <Object>[]},
  });
}

class Opened {
  final open = <String>[];
  final merge = <String>[];
}

Future<(PagesWorkspace, Opened)> openAutomations(
  WidgetTester tester,
  PagesApi api, {
  List<Session>? sessions,
  Brightness brightness = Brightness.light,
}) async {
  final workspace = PagesWorkspace(api, sessions: sessions ?? runs());
  final opened = Opened();
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) => showAutomationsPage(
          context,
          space: workspace.space,
          onOpen: opened.open.add,
          onChanges: opened.open.add,
          onMerge: opened.merge.add,
          timeZone: 'UTC',
        ),
      ),
      brightness,
    ),
  );
  await tester.pumpAndSettle();
  return (workspace, opened);
}

/// 換到「任务」那一頁。
Future<void> toTasks(WidgetTester tester) async {
  await tester.tap(named('任务'));
  await tester.pumpAndSettle();
}

void main() {
  Future<void> fixed(Future<void> Function() body) => withClock(Clock.fixed(_now), body);

  for (final brightness in lightOnly) {
    testWidgets('收件箱（${brightness.name}）', (tester) async {
      await fixed(() async {
        await openAutomations(tester, autoApi(), brightness: brightness);
        expect(find.text('收件箱 1'), findsOneWidget);
        expect(find.text('任务 2'), findsOneWidget);
        expect(find.text('今天 10:20'), findsOneWidget);
        expect(find.text('工作中 · 9 分钟'), findsOneWidget);
        expect(find.textContaining('完成了 · 发现两个失败的测试，已经修好 · 2 个文件 +34 −3', findRichText: true), findsOneWidget);
        expect(find.text('已结束'), findsOneWidget);
        expect(find.text('已归档 1 个'), findsOneWidget);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/automations_inbox_${brightness.name}.png'),
        );
      });
    });
  }

  testWidgets('任务（light）：立即运行、開關', (tester) async {
    await fixed(() async {
      final api = autoApi(run: const ApiError('会话已达上限', 400));
      await openAutomations(tester, api);
      await toTasks(tester);
      expect(find.text('工作日 09:00 · 下次 明天 09:00 · web-app · Claude Code'), findsOneWidget);
      expect(find.text('每 6 小时 · 已暂停 · web-app · Codex'), findsOneWidget);
      expect(find.text('上次 昨天 21:00：项目目录不在了'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/automations_tasks_light.png'));
      await tester.tap(named('立即运行').first);
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/automations/a1/run'), hasLength(1));
      expect(find.text('「每天早上巡检」没能开始：会话已达上限'), findsOneWidget);
      await tester.tap(named('依赖更新检查：已暂停'));
      await tester.pumpAndSettle();
      expect(api.sent('PATCH', '/automations/a2').single.$3, {'enabled': true});
      expect(named('依赖更新检查：开着'), findsOneWidget);
    });
  });

  testWidgets('收件箱：點一列打開；看改动；合并…；做完的直接歸檔，還在做的先確認', (tester) async {
    await fixed(() async {
      final api = autoApi();
      final (workspace, opened) = await openAutomations(tester, api);
      await tester.tap(named('合并…'));
      await tester.pump();
      expect(opened.merge, ['run-today']);
      await tester.tap(named('归档「每天早上巡检」').first);
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/sessions/batch').single.$3, {
        'action': 'hide',
        'ids': ['run-today'],
      });
      expect(workspace.session('run-today')?.hiddenAt, isNotNull);
      expect(find.text('已归档 2 个'), findsOneWidget);
      // 還在做：先確認，0.6 秒後才按得下。
      await tester.tap(named('归档「依赖更新检查」'));
      await tester.pump();
      await tester.tap(named('结束并归档'), warnIfMissed: false);
      await tester.pump();
      expect(api.sent('POST', '/sessions/batch'), hasLength(1));
      await tester.pump(const Duration(milliseconds: 700));
      await tester.tap(named('结束并归档'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/sessions/batch'), hasLength(2));
      // 已歸檔的展開來看，點一列打開那個會話（這一頁收起）。
      await tester.tap(named('已归档 3 个'));
      await tester.pumpAndSettle();
      await tester.tap(named('依赖更新检查'));
      await tester.pumpAndSettle();
      expect(opened.open, ['run-busy']);
      expect(find.byType(AutomationsPage), findsNothing);
    });
  });

  for (final brightness in lightOnly) {
    testWidgets('改一個任務（${brightness.name}）', (tester) async {
      await fixed(() async {
        await openAutomations(tester, autoApi(), brightness: brightness);
        await toTasks(tester);
        await tester.tap(find.bySemanticsLabel('每天早上巡检'));
        await tester.pumpAndSettle();
        expect(find.text('更改自动保存'), findsOneWidget);
        expect(find.text('照 Asia/Singapore 的时间；执行内核离线期间错过的任务会在恢复后补跑一次。'), findsOneWidget);
        expect(find.text('安全的操作自动执行，有风险的会停下来等你批准（在收件箱里看得到）'), findsOneWidget);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/automations_edit_${brightness.name}.png'),
        );
      });
    });
  }

  testWidgets('改既有的：選的馬上存，打字的離開輸入框才存；刪除先確認', (tester) async {
    await fixed(() async {
      final api = autoApi();
      await openAutomations(tester, api);
      await toTasks(tester);
      await tester.tap(find.bySemanticsLabel('每天早上巡检'));
      await tester.pumpAndSettle();
      // 週六加進來：馬上存。
      await tester.tap(named('周六'));
      await tester.pumpAndSettle();
      expect(api.sent('PATCH', '/automations/a1').last.$3, {
        'schedule': {
          'kind': 'weekly',
          'days': [1, 2, 3, 4, 5, 6],
          'time': '09:00',
        },
      });
      expect(find.text('已保存'), findsOneWidget);
      // 名稱：打字不存，離開輸入框才存。
      await tester.enterText(find.byType(EditableText).first, '早上巡检');
      await tester.pump();
      expect(api.sent('PATCH', '/automations/a1'), hasLength(1));
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      expect(api.sent('PATCH', '/automations/a1').last.$3, {'name': '早上巡检'});
      // 審批模式：照 CLI 的適配器算參數。
      await tester.ensureVisible(named('自动改文件'));
      await tester.pumpAndSettle();
      await tester.tap(named('自动改文件'));
      await tester.pumpAndSettle();
      expect(api.sent('PATCH', '/automations/a1').last.$3, {
        'args': ['--permission-mode', 'acceptEdits'],
        'start': {'mode': 'acceptEdits'},
      });
      await tester.ensureVisible(named('没有发现时自动归档'));
      await tester.pumpAndSettle();
      await tester.tap(named('没有发现时自动归档'));
      await tester.pumpAndSettle();
      expect(api.sent('PATCH', '/automations/a1').last.$3, {'quiet': false});
      // 刪除：先問，0.6 秒後才按得下；刪掉了回到任務那一頁。
      await tester.ensureVisible(named('删除定时任务…'));
      await tester.tap(named('删除定时任务…'));
      await tester.pump();
      // 剛改過名稱：寫現在的名稱。
      expect(find.text('删除「早上巡检」？跑出来的会话照样留着。'), findsOneWidget);
      await tester.ensureVisible(find.bySemanticsLabel('删除'));
      await tester.tap(find.bySemanticsLabel('删除'), warnIfMissed: false);
      await tester.pump();
      expect(api.sent('DELETE', '/automations/a1'), isEmpty);
      await tester.pump(const Duration(milliseconds: 700));
      await tester.tap(find.bySemanticsLabel('删除'));
      await tester.pumpAndSettle();
      expect(api.sent('DELETE', '/automations/a1'), hasLength(1));
      expect(find.byType(AutomationEditor), findsNothing);
      expect(find.text('任务 1'), findsOneWidget);
    });
  });

  for (final brightness in Brightness.values) {
    testWidgets('「几点」的時間滾輪（${brightness.name}）', (tester) async {
      await fixed(() async {
        await openAutomations(tester, autoApi(), brightness: brightness);
        await toTasks(tester);
        await tester.tap(find.bySemanticsLabel('每天早上巡检'));
        await tester.pumpAndSettle();
        await tester.tap(named('几点'));
        await tester.pumpAndSettle();
        expect(find.byType(CupertinoDatePicker), findsOneWidget);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/automations_time_${brightness.name}.png'),
        );
      });
    });
  }

  testWidgets('「每隔几小时」跟「几点」同一種框：40 高、圓角 10', (tester) async {
    await fixed(() async {
      await openAutomations(tester, autoApi());
      await toTasks(tester);
      await tester.tap(find.bySemanticsLabel('依赖更新检查'));
      await tester.pumpAndSettle();
      final box = find.descendant(
        of: find.byWidgetPredicate((widget) => widget is LabeledField && widget.label == '每隔几小时'),
        matching: find.byType(AnimatedContainer),
      );
      expect(tester.getSize(box).height, 40);
      expect(
        (tester.widget<AnimatedContainer>(box).decoration! as BoxDecoration).borderRadius,
        BorderRadius.circular(10),
      );
    });
  });

  testWidgets('「几点」：轉動滾輪只改這一頁，收起才存；再打開從選好的時間開始', (tester) async {
    await fixed(() async {
      final api = autoApi();
      await openAutomations(tester, api);
      await toTasks(tester);
      await tester.tap(find.bySemanticsLabel('每天早上巡检'));
      await tester.pumpAndSettle();
      final field = named('几点');
      expect(tester.getSemantics(field).value, '09:00');
      expect(tester.getSize(field).height, 40);
      await tester.tap(field);
      await tester.pumpAndSettle();
      final picker = tester.widget<CupertinoDatePicker>(find.byType(CupertinoDatePicker));
      expect(picker.use24hFormat, isTrue);
      expect(picker.initialDateTime.hour, 9);
      picker.onDateTimeChanged(DateTime(2000, 1, 1, 21, 30));
      await tester.pump();
      expect(tester.getSemantics(named('几点')).value, '21:30');
      expect(api.sent('PATCH', '/automations/a1'), isEmpty);
      // 點滾輪外面收起：存。
      await tester.tapAt(const Offset(396, 120));
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoDatePicker), findsNothing);
      expect(api.sent('PATCH', '/automations/a1').single.$3, {
        'schedule': {
          'kind': 'weekly',
          'days': [1, 2, 3, 4, 5],
          'time': '21:30',
        },
      });
      await tester.tap(named('几点'));
      await tester.pumpAndSettle();
      expect(tester.widget<CupertinoDatePicker>(find.byType(CupertinoDatePicker)).initialDateTime.hour, 21);
      // 沒轉就收起：沒改不存。
      await tester.tap(named('几点'));
      await tester.pumpAndSettle();
      expect(api.sent('PATCH', '/automations/a1'), hasLength(1));
    });
  });

  testWidgets('新建（light）：都填好了才能建立，建好回到任務那一頁', (tester) async {
    await fixed(() async {
      final api = autoApi(automations: const []);
      await openAutomations(tester, api, sessions: [pagesSession('s1')]);
      expect(find.text('还没有定时任务跑过。'), findsOneWidget);
      await tester.tap(named('新建定时任务'));
      await tester.pumpAndSettle();
      expect(find.text('填写名称'), findsOneWidget);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/automations_new_light.png'));
      await tester.tap(named('创建'), warnIfMissed: false);
      await tester.pump();
      expect(api.sent('POST', '/automations'), isEmpty);
      final fields = find.byType(EditableText);
      await tester.enterText(fields.at(0), '每天早上巡检');
      await tester.enterText(fields.at(1), '跑一遍测试');
      await tester.pump();
      await tester.tap(named('每隔几小时'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).at(2), '12');
      await tester.pump();
      await tester.tap(named('Codex'));
      await tester.pumpAndSettle();
      expect(find.text('可读写工作区的文件、执行命令；访问网络或修改工作区以外的文件前停下来等你批准（在收件箱里看得到）'), findsOneWidget);
      await tester.ensureVisible(named('创建'));
      await tester.tap(named('创建'));
      await tester.pumpAndSettle();
      final body = api.sent('POST', '/automations').single.$3! as Map;
      expect(body['name'], '每天早上巡检');
      expect(body['prompt'], '跑一遍测试');
      expect(body['projectId'], 'p1');
      expect(body['agent'], 'codex');
      expect(body['start'], {'mode': 'auto'});
      expect(body['schedule'], {'kind': 'interval', 'hours': 12});
      expect(body['timeZone'], 'UTC');
      expect(body['worktree'], true);
      expect(body['quiet'], true);
      expect(body['enabled'], true);
      expect(find.byType(AutomationEditor), findsNothing);
      expect(find.text('任务 1'), findsOneWidget);
      expect(find.textContaining('每 12 小时 · 下次 明天 09:00'), findsOneWidget);
    });
  });

  testWidgets('事件連線送來新的清單就換上', (tester) async {
    await fixed(() async {
      final api = autoApi();
      final (workspace, _) = await openAutomations(tester, api);
      expect(find.text('任务 2'), findsOneWidget);
      // 另一台裝置刪了一個：ServerSpace 把事件交給登記過的。
      workspace.space.deliver({
        'type': 'automations',
        'automations': [_a2()],
      });
      await tester.pumpAndSettle();
      expect(find.text('任务 1'), findsOneWidget);
    });
  });
}
