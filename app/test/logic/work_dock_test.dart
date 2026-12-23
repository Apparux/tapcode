// 輸入卡上方的工作小卡寫什麼（lib/logic/work_dock.dart）：網頁端寫在 web/src/Conversation.tsx 的元件裡、沒有 vitest
// 案例，這裡照它的寫法列出各種情況。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/work_dock.dart';

void main() {
  final asked = UserEvent(uuid: 'u1', at: 1000, text: '用子代理慢慢查一下');
  final lint = ToolEvent(
    uuid: 't1',
    at: 1200,
    id: 'lint',
    name: 'Bash',
    summary: 'npm run lint',
    description: '检查代码风格',
  );
  final linted = ResultEvent(uuid: 'r1', at: 1500, id: 'lint', ok: true, text: 'ok');
  final build = ToolEvent(uuid: 't2', at: 1600, id: 'build', name: 'Bash', summary: 'npm run build');

  group('shownTool', () {
    test('有還沒結果的命令（CLI 正在執行它）：寫它', () {
      final timeline = buildTimeline([asked, lint, linted, build]);
      expect(timeline.open?.id, 'build');
      expect(shownTool(timeline.items, timeline.open)?.id, 'build');
    });

    test('命令之間的空檔：仍是這一輪最後一個命令', () {
      final timeline = buildTimeline([asked, lint, linted]);
      expect(timeline.open, isNull);
      expect(shownTool(timeline.items, null)?.id, 'lint');
    });

    test('這一輪還沒有命令、或換了下一輪：沒有', () {
      expect(shownTool(buildTimeline([asked]).items, null), isNull);
      final next = buildTimeline([
        asked,
        lint,
        linted,
        AssistantEvent(uuid: 'a1', at: 1700, text: '好了'),
        TurnEvent(at: 1800, ms: 800),
        UserEvent(uuid: 'u2', at: 2000, text: '再看看'),
      ]);
      expect(shownTool(next.items, null), isNull);
    });
  });

  group('shownThought', () {
    test('這一輪最後一項是有標題的思考：寫標題', () {
      final timeline = buildTimeline([asked, ThinkingEvent(uuid: 'k1', at: 1100, text: '想一想', title: 'Running tests')]);
      expect(shownThought(timeline.items, null), 'Running tests');
    });

    test('有命令在跑、或最後一項不是思考：不寫', () {
      final thinking = buildTimeline([
        asked,
        ThinkingEvent(uuid: 'k1', at: 1100, text: '想一想', title: 'Running tests'),
        build,
      ]);
      expect(shownThought(thinking.items, thinking.open), isNull);
      final answered = buildTimeline([
        asked,
        ThinkingEvent(uuid: 'k1', at: 1100, text: '想一想', title: 'Running tests'),
        AssistantEvent(uuid: 'a1', at: 1200, text: '好'),
      ]);
      expect(shownThought(answered.items, null), isNull);
    });
  });

  group('workDockOf', () {
    test('這一輪還在進行、有命令在跑：寫命令、轉圈', () {
      final timeline = buildTimeline([asked, lint, linted, build]);
      final dock = workDockOf(timeline, live: true, pending: false);
      expect(dock?.tool?.id, 'build');
      expect(dock?.running, isTrue);
      expect(dock?.tasks, isEmpty);
    });

    test('在等你回應時命令不轉圈（照舊寫著）', () {
      final timeline = buildTimeline([asked, build]);
      expect(workDockOf(timeline, live: true, pending: true)?.running, isFalse);
    });

    test('這一輪不在進行（做完了、在等你）：不寫命令；沒有任務時整張不出現', () {
      final timeline = buildTimeline([asked, lint, linted]);
      expect(workDockOf(timeline, live: false, pending: false), isNull);
    });

    test('任務清單：這一輪進行中列出；做完了這一輪、任務也全部完成時收起；還有沒做完的照樣列出', () {
      final tasks = TasksEvent(
        at: 1100,
        items: [
          Task(id: '1', subject: '查第 1 部分', status: 'completed'),
          Task(id: '2', subject: '查第 2 部分', status: 'in_progress'),
        ],
      );
      final working = buildTimeline([asked, tasks, lint]);
      expect(workDockOf(working, live: true, pending: false)?.tasks.length, 2);
      // 這一輪停下來了，還有沒做完的任務：只列任務。
      final paused = workDockOf(working, live: false, pending: false);
      expect(paused?.tool, isNull);
      expect(paused?.tasks.length, 2);
      final done = buildTimeline([
        asked,
        TasksEvent(
          at: 1100,
          items: [
            Task(id: '1', subject: '查第 1 部分', status: 'completed'),
            Task(id: '2', subject: '查第 2 部分', status: 'completed'),
          ],
        ),
      ]);
      expect(workDockOf(done, live: false, pending: false), isNull);
      expect(workDockOf(done, live: true, pending: false)?.tasks.length, 2);
    });

    // agy 的 update_steps 有 done（後端換成 completed）、skipped、failed 三種結束的狀態。
    final steps = TasksEvent(
      at: 1100,
      items: [
        Task(id: '0', subject: '读代码', status: 'completed'),
        Task(id: '1', subject: '补文档', status: 'skipped'),
        Task(id: '2', subject: '跑测试', status: 'failed'),
      ],
    );
    final unfinished = TasksEvent(
      at: 1100,
      items: [
        Task(id: '0', subject: '读代码', status: 'completed'),
        Task(id: '1', subject: '收尾', status: 'in_progress'),
      ],
    );
    final replied = AssistantEvent(uuid: 'a1', at: 1700, text: '都做完了');
    final turn = TurnEvent(at: 1800, ms: 800);
    final next = UserEvent(uuid: 'u2', at: 2000, text: '再看看');

    test('跳過、失敗的任務也算走完：只剩它們與做完的時，這一輪結束就收起', () {
      final timeline = buildTimeline([asked, steps]);
      expect(workDockOf(timeline, live: true, pending: false)?.tasks.length, 3);
      expect(workDockOf(timeline, live: false, pending: false), isNull);
      expect(workDockOf(timeline, live: false, pending: false, turnTasks: true), isNull);
    });

    test('之前那一輪走完的清單：下一輪工作時不再列出；下一輪又動到清單時照樣列出', () {
      final later = buildTimeline([asked, steps, replied, turn, next, lint]);
      final dock = workDockOf(later, live: true, pending: false);
      expect(dock?.tool?.id, 'lint');
      expect(dock?.tasks, isEmpty);
      // 還沒收尾就送出下一則提問（中途打斷的那一輪）也一樣。
      expect(workDockOf(buildTimeline([asked, steps, next, lint]), live: true, pending: false)?.tasks, isEmpty);
      final touched = buildTimeline([asked, steps, replied, turn, next, steps]);
      expect(workDockOf(touched, live: true, pending: false)?.tasks.length, 3);
    });

    test('清單只在一輪裡有效的 CLI（agy）：那一輪收尾、或送出下一則提問後，沒走完的清單也收起', () {
      final ended = buildTimeline([asked, unfinished, replied, turn]);
      expect(workDockOf(ended, live: false, pending: false, turnTasks: true), isNull);
      // 其他 CLI（Claude Code 的 TaskCreate 清單會跨輪留著）照舊列出。
      expect(workDockOf(ended, live: false, pending: false)?.tasks.length, 2);
      final asking = buildTimeline([asked, unfinished, next]);
      expect(workDockOf(asking, live: true, pending: false, turnTasks: true), isNull);
      // 這一輪還沒收尾：在等你回應、先停下來等子代理時照樣列出。
      final waiting = buildTimeline([asked, unfinished, lint]);
      expect(workDockOf(waiting, live: false, pending: true, turnTasks: true)?.tasks.length, 2);
      final paused = buildTimeline([asked, unfinished, PauseEvent(at: 1700, agents: 1)]);
      expect(workDockOf(paused, live: true, pending: false, turnTasks: true)?.tasks.length, 2);
      // 下一輪重列了清單：照樣列出。
      final relisted = buildTimeline([asked, unfinished, replied, turn, next, unfinished]);
      expect(workDockOf(relisted, live: true, pending: false, turnTasks: true)?.tasks.length, 2);
    });

    test('從一輪收尾的存檔點接著建，跟整份重建一樣記得清單是之前那一輪留下的', () {
      final list = <TranscriptEvent>[asked, unfinished, replied, turn];
      final cache = buildTimelineIncremental(EventLog.of(list), null);
      expect(cache.timeline.tasksStale, isTrue);
      list.add(lint);
      final appended = buildTimelineIncremental(EventLog.of(list), cache).timeline;
      expect(appended.tasksStale, isTrue);
      expect(workDockOf(appended, live: true, pending: false, turnTasks: true)?.tasks, isEmpty);
      list.add(unfinished);
      expect(buildTimelineIncremental(EventLog.of(list), cache).timeline.tasksStale, isFalse);
    });

    test('想好的下一步：沒有命令在跑時寫它', () {
      final timeline = buildTimeline([
        asked,
        lint,
        linted,
        ThinkingEvent(uuid: 'k1', at: 1600, text: '想一想', title: 'Running tests'),
      ]);
      final dock = workDockOf(timeline, live: true, pending: false);
      expect(dock?.thought, 'Running tests');
      expect(dock?.tool?.id, 'lint');
      expect(dock?.running, isFalse);
    });
  });

  group('canCollapseWorkDock 與 summarizeWorkDock', () {
    final threeTasks = [
      Task(id: '1', subject: '查第 1 部分', status: 'completed'),
      Task(id: '2', subject: '查第 2 部分', status: 'in_progress'),
      Task(id: '3', subject: '查第 3 部分', status: 'pending'),
    ];
    final doneTasks = [
      Task(id: '1', subject: '查第 1 部分', status: 'completed'),
      Task(id: '2', subject: '查第 2 部分', status: 'completed'),
    ];
    final pendingOnlyTasks = [
      Task(id: '1', subject: '查第 1 部分', status: 'pending'),
      Task(id: '2', subject: '查第 2 部分', status: 'pending'),
    ];

    test('單列工作小卡且無分派／子代理時不可收合，多列或展開詳情後才可收合', () {
      final onlyTool = workDockOf(buildTimeline([asked, build]), live: true, pending: false)!;
      expect(canCollapseWorkDock(onlyTool), isFalse);
      expect(canCollapseWorkDock(onlyTool, toolExpanded: true), isTrue);
      expect(
        canCollapseWorkDock(onlyTool, dispatch: const WorkDockDispatchSummary(subagents: 1, runningSubagents: 1)),
        isTrue,
      );

      final onlyTasks = workDockOf(
        buildTimeline([asked, TasksEvent(at: 1100, items: threeTasks)]),
        live: false,
        pending: false,
      )!;
      expect(canCollapseWorkDock(onlyTasks), isFalse);
      expect(canCollapseWorkDock(onlyTasks, tasksExpanded: true), isTrue);
      expect(canCollapseWorkDock(onlyTasks, dispatch: const WorkDockDispatchSummary(tasks: 1)), isTrue);

      final toolAndTasks = workDockOf(
        buildTimeline([asked, TasksEvent(at: 1100, items: threeTasks), build]),
        live: true,
        pending: false,
      )!;
      expect(canCollapseWorkDock(toolAndTasks), isTrue);
    });

    test('單行摘要正確組裝命令、任務進度、子代理、派工、順便問與無障礙文字', () {
      final toolAndTasks = workDockOf(
        buildTimeline([asked, TasksEvent(at: 1100, items: threeTasks), build]),
        live: true,
        pending: false,
      )!;
      final summary = summarizeWorkDock(
        toolAndTasks,
        dispatch: const WorkDockDispatchSummary(tasks: 1, asides: 2, subagents: 3, runningSubagents: 2),
      );
      expect(summary.primaryText, '运行 npm run build');
      expect(summary.badges, [
        (text: '任务 1/3', done: false, accent: true),
        (text: '子代理 2/3', done: false, accent: true),
        (text: '派工 1', done: false, accent: false),
        (text: '顺便问 2', done: false, accent: false),
      ]);
      expect(summary.semanticsLabel, '工作详情已收起：运行 npm run build，任务 1/3，子代理 2/3，派工 1，顺便问 2，点击展开');
    });

    test('全部子代理運行中顯示總數，任務全完成徽章標為完成，無命令時回落進行中任務或任務進度', () {
      final allDone = workDockOf(
        buildTimeline([asked, TasksEvent(at: 1100, items: doneTasks), lint]),
        live: true,
        pending: false,
      )!;
      final s1 = summarizeWorkDock(allDone, dispatch: const WorkDockDispatchSummary(subagents: 2, runningSubagents: 2));
      expect(s1.primaryText, '运行 检查代码风格');
      expect(s1.badges, [(text: '任务 2/2', done: true, accent: false), (text: '子代理 2', done: false, accent: true)]);

      // 無命令、有進行中任務：主文字寫進行中任務標題，右側保留任務進度徽章。
      final inProgressOnly = workDockOf(
        buildTimeline([asked, TasksEvent(at: 1100, items: threeTasks)]),
        live: false,
        pending: false,
      )!;
      final s2 = summarizeWorkDock(inProgressOnly, dispatch: const WorkDockDispatchSummary(subagents: 1));
      expect(s2.primaryText, '查第 2 部分');
      expect(s2.badges, [(text: '任务 1/3', done: false, accent: true), (text: '子代理 1', done: false, accent: false)]);

      // 無命令、無進行中任務：主文字寫「任务 0/2」，右側不再重複任務徽章。
      final pendingOnly = workDockOf(
        buildTimeline([asked, TasksEvent(at: 1100, items: pendingOnlyTasks)]),
        live: false,
        pending: false,
      )!;
      final s3 = summarizeWorkDock(pendingOnly, dispatch: const WorkDockDispatchSummary(tasks: 2));
      expect(s3.primaryText, '任务 0/2');
      expect(s3.badges, [(text: '派工 2', done: false, accent: false)]);

      // 思考標題搭配任務進度：主文字以「思考 …」優先，右側保留任務進度與子代理徽章。
      final thoughtWithTasks = workDockOf(
        buildTimeline([
          asked,
          TasksEvent(at: 1100, items: threeTasks),
          ThinkingEvent(uuid: 'th1', at: 1200, text: '先确认窄屏布局', title: '核对边界条件'),
        ]),
        live: true,
        pending: false,
      )!;
      expect(canCollapseWorkDock(thoughtWithTasks), isTrue);
      final s4 = summarizeWorkDock(
        thoughtWithTasks,
        dispatch: const WorkDockDispatchSummary(subagents: 1, runningSubagents: 1),
      );
      expect(s4.primaryText, '思考 核对边界条件');
      expect(s4.badges, [(text: '任务 1/3', done: false, accent: true), (text: '子代理 1', done: false, accent: true)]);
      expect(s4.semanticsLabel, '工作详情已收起：思考 核对边界条件，任务 1/3，子代理 1，点击展开');
    });
  });
}
