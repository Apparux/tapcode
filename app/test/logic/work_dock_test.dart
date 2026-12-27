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
    test('正在執行的命令與想好的下一步寫在對話最後那一行：沒有任務時整張不出現', () {
      expect(workDockOf(buildTimeline([asked, lint, linted, build]), live: true), isNull);
      expect(
        workDockOf(
          buildTimeline([asked, ThinkingEvent(uuid: 'k1', at: 1100, text: '想一想', title: 'Running tests')]),
          live: true,
        ),
        isNull,
      );
      expect(workDockOf(buildTimeline([asked, lint, linted]), live: false), isNull);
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
      expect(workDockOf(working, live: true)?.tasks.length, 2);
      // 這一輪停下來了，還有沒做完的任務：只列任務。
      final paused = workDockOf(working, live: false);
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
      expect(workDockOf(done, live: false), isNull);
      expect(workDockOf(done, live: true)?.tasks.length, 2);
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
      expect(workDockOf(timeline, live: true)?.tasks.length, 3);
      expect(workDockOf(timeline, live: false), isNull);
      expect(workDockOf(timeline, live: false, turnTasks: true), isNull);
    });

    test('之前那一輪走完的清單：下一輪工作時不再列出；下一輪又動到清單時照樣列出', () {
      final later = buildTimeline([asked, steps, replied, turn, next, lint]);
      expect(workDockOf(later, live: true), isNull);
      // 還沒收尾就送出下一則提問（中途打斷的那一輪）也一樣。
      expect(workDockOf(buildTimeline([asked, steps, next, lint]), live: true), isNull);
      final touched = buildTimeline([asked, steps, replied, turn, next, steps]);
      expect(workDockOf(touched, live: true)?.tasks.length, 3);
    });

    test('清單只在一輪裡有效的 CLI（agy）：那一輪收尾、或送出下一則提問後，沒走完的清單也收起', () {
      final ended = buildTimeline([asked, unfinished, replied, turn]);
      expect(workDockOf(ended, live: false, turnTasks: true), isNull);
      // 其他 CLI（Claude Code 的 TaskCreate 清單會跨輪留著）照舊列出。
      expect(workDockOf(ended, live: false)?.tasks.length, 2);
      final asking = buildTimeline([asked, unfinished, next]);
      expect(workDockOf(asking, live: true, turnTasks: true), isNull);
      // 這一輪還沒收尾：在等你回應、先停下來等子代理時照樣列出。
      final waiting = buildTimeline([asked, unfinished, lint]);
      expect(workDockOf(waiting, live: false, turnTasks: true)?.tasks.length, 2);
      final paused = buildTimeline([asked, unfinished, PauseEvent(at: 1700, agents: 1)]);
      expect(workDockOf(paused, live: true, turnTasks: true)?.tasks.length, 2);
      // 下一輪重列了清單：照樣列出。
      final relisted = buildTimeline([asked, unfinished, replied, turn, next, unfinished]);
      expect(workDockOf(relisted, live: true, turnTasks: true)?.tasks.length, 2);
    });

    test('從一輪收尾的存檔點接著建，跟整份重建一樣記得清單是之前那一輪留下的', () {
      final list = <TranscriptEvent>[asked, unfinished, replied, turn];
      final cache = buildTimelineIncremental(EventLog.of(list), null);
      expect(cache.timeline.tasksStale, isTrue);
      list.add(lint);
      final appended = buildTimelineIncremental(EventLog.of(list), cache).timeline;
      expect(appended.tasksStale, isTrue);
      expect(workDockOf(appended, live: true, turnTasks: true), isNull);
      list.add(unfinished);
      expect(buildTimelineIncremental(EventLog.of(list), cache).timeline.tasksStale, isFalse);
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

    WorkDockData tasksOf(List<Task> tasks, {bool live = false}) =>
        workDockOf(buildTimeline([asked, TasksEvent(at: 1100, items: tasks), build]), live: live)!;

    test('只有任務一列時不可收合，有派出去的工作或展開清單後才可收合', () {
      final tasks = tasksOf(threeTasks);
      expect(canCollapseWorkDock(tasks), isFalse);
      expect(canCollapseWorkDock(tasks, tasksExpanded: true), isTrue);
      expect(canCollapseWorkDock(tasks, dispatch: const WorkDockDispatchSummary(tasks: 1)), isTrue);
      expect(
        canCollapseWorkDock(tasks, dispatch: const WorkDockDispatchSummary(subagents: 1, runningSubagents: 1)),
        isTrue,
      );
    });

    test('單行摘要寫在做的任務，右側是任務進度、子代理、派工、順便問；命令在跑時也不改寫它', () {
      final summary = summarizeWorkDock(
        tasksOf(threeTasks, live: true),
        dispatch: const WorkDockDispatchSummary(tasks: 1, asides: 2, subagents: 3, runningSubagents: 2),
      );
      expect(summary.primaryText, '查第 2 部分');
      expect(summary.badges, [
        (text: '任务 1/3', done: false, accent: true),
        (text: '子代理 2/3', done: false, accent: true),
        (text: '派工 1', done: false, accent: false),
        (text: '顺便问 2', done: false, accent: false),
      ]);
      expect(summary.semanticsLabel, '工作详情已收起：查第 2 部分，任务 1/3，子代理 2/3，派工 1，顺便问 2，点击展开');
    });

    test('沒有在做的任務時寫任務進度，不再重複任務徽章；全部子代理執行中時只寫總數', () {
      final done = summarizeWorkDock(
        tasksOf(doneTasks, live: true),
        dispatch: const WorkDockDispatchSummary(subagents: 2, runningSubagents: 2),
      );
      expect(done.primaryText, '任务 2/2');
      expect(done.badges, [(text: '子代理 2', done: false, accent: true)]);

      final pending = summarizeWorkDock(tasksOf(pendingOnlyTasks), dispatch: const WorkDockDispatchSummary(tasks: 2));
      expect(pending.primaryText, '任务 0/2');
      expect(pending.badges, [(text: '派工 2', done: false, accent: false)]);
    });
  });
}
