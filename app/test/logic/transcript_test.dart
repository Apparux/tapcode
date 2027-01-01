// 搬自 web/src/transcript.test.ts：同一批案例、同樣的預期值。vitest 的 toMatchObject 寫成 isA().having()（只比列出的
// 欄位），toBe 寫成 same（同一個物件），網頁端的 undefined 是 null。
// 「長對話先畫最後一段」那一項測的是 web/src/Conversation.tsx 的 alignStart，不在 transcript.ts：搬對話畫面時跟著搬。
// 「有份量的回覆」（standsAlone）是這裡才有的規則。最後幾組不在 transcript.test.ts：增量建時間線搬自 web/src/timelineIncremental.test.ts；沿用的項目與摺疊取自
// web/src/incremental.test.ts（只留 transcript.ts 的部分，單位對照表、跳轉點屬於 virtualList.ts、railPrompts.ts）；
// 從 JSON 讀是這裡才有的（網頁端直接把 JSON 當成型別用）。
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart' show Json;
import 'package:tap_code/logic/transcript.dart';

final events = <TranscriptEvent>[
  UserEvent(uuid: 'u1', at: 1000, text: '修一下登录页'),
  ThinkingEvent(uuid: 'a1', at: 1100, text: '先看看'),
  ToolEvent(uuid: 'a1', at: 1200, id: 't1', name: 'Read', summary: 'src/Login.tsx'),
  ResultEvent(uuid: 'r1', at: 1300, id: 't1', ok: true),
  ToolEvent(uuid: 'a2', at: 1400, id: 't2', name: 'Edit', summary: 'src/Login.tsx'),
  ResultEvent(
    uuid: 'r2',
    at: 1500,
    id: 't2',
    ok: true,
    diff: [
      Hunk(oldStart: 1, oldLines: 1, newStart: 1, newLines: 1, lines: ['-a', '+b']),
    ],
    added: 1,
    removed: 1,
  ),
  TaskEvent(at: 1550, op: 'create', id: '1', subject: '修复遮挡'),
  TaskEvent(at: 1560, op: 'update', id: '1', status: 'in_progress'),
  AssistantEvent(uuid: 'a3', at: 1600, text: '改好了。'),
  TurnEvent(at: 1700, ms: 700),
  TitleEvent(text: '修复登录页'),
  ModeEvent(value: 'acceptEdits'),
];

/// 項目的種類，照網頁端的字串（`timeline.items.map((item) => item.type)`）。
List<String> types(List<Item> items) => [for (final item in items) item.type.name];

void main() {
  test('compaction clears the previous context usage but keeps the window', () {
    final before = StatusEvent(
      CliStatus(
        model: 'claude-opus-5-5',
        contextTokens: 691103,
        contextWindow: 1000000,
        contextUsage: ContextParts(input: 691103, cacheRead: 0, cacheWrite: 0, output: 0),
      ),
    );
    final compact = CompactEvent();
    final legacy = buildTimeline([before, compact]).status!;
    expect(legacy.contextTokens, isNull);
    expect(legacy.contextUsage, isNull);
    expect(legacy.contextWindow, 1000000);
    final after = buildTimeline([before, compact, StatusEvent(CliStatus(contextTokens: 9487))]).status!;
    expect(after.contextTokens, 9487);
    expect(after.contextUsage, isNull);
    expect(after.model, 'claude-opus-5-5');
  });
  group('回覆用的模型與思考強度', () {
    test('回覆帶上自己的模型，思考強度取當時最新的狀態', () {
      final timeline = buildTimeline([
        StatusEvent(CliStatus(effort: 'max')),
        UserEvent(uuid: 'u1', text: '改一下'),
        AssistantEvent(uuid: 'a1', text: '好', model: 'claude-opus-5-5'),
        StatusEvent(CliStatus(effort: 'low')),
        AssistantEvent(uuid: 'a2', text: '再來', model: 'claude-sonnet-5-5[1m]', fast: true),
      ]);
      expect(
        [
          for (final item in timeline.items)
            if (item is AssistantItem) (model: item.model, effort: item.effort, fast: item.fast),
        ],
        [
          (model: 'claude-opus-5-5', effort: 'max', fast: null),
          (model: 'claude-sonnet-5-5[1m]', effort: 'low', fast: true),
        ],
      );
    });

    test('摺疊列上的模型名稱只寫系列與版本；Codex 的照它自己的寫法，合成的不顯示', () {
      expect(turnModel('claude-opus-5-5'), 'Opus 5.5');
      expect(turnModel('claude-sonnet-5-5[1m]'), 'Sonnet 5.5');
      expect(turnModel('gpt-5.5-codex'), 'GPT-5.5-Codex');
      expect(turnModel('o3'), 'o3');
      expect(turnModel('<synthetic>'), isNull);
      expect(turnModel(null), isNull);
    });

    test('經代理、雲端平台轉送的模型去掉前面的路由', () {
      expect(turnModel('sub2/gpt-6.1-sol'), 'GPT-6.1-Sol');
      expect(turnModel('anthropic/claude-opus-5-5'), 'Opus 5.5');
      expect(turnModel('us.anthropic.claude-sonnet-5-5-20260101-v1:0'), 'Sonnet 5.5');
      expect(modelLabel(CliStatus(model: 'sub2/gpt-6.1-sol')), 'GPT-6.1-Sol');
      expect(modelLabel(CliStatus(model: 'x', modelName: 'GPT-6.1-Sol')), 'GPT-6.1-Sol');
    });

    test('模型中途回退：自成一條通知，寫「模型从 X 切换到 Y」', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u1', text: '继续'),
        AssistantEvent(uuid: 'a1', text: '好', model: 'claude-opus-5-5'),
        FallbackEvent(from: 'claude-opus-5-5', to: 'claude-opus-4-8'),
        AssistantEvent(uuid: 'a2', text: '接着做', model: 'claude-opus-4-8'),
      ]);
      expect(
        [
          for (final item in timeline.items)
            if (item is FallbackItem) (type: item.type.name, from: item.from, to: item.to),
        ],
        [(type: 'fallback', from: 'claude-opus-5-5', to: 'claude-opus-4-8')],
      );
      expect(fallbackText('claude-opus-5-5', 'claude-opus-4-8'), '模型从 Opus 5.5 切换到 Opus 4.8');
      // 認不出的模型 ID 照原樣寫。
      expect(fallbackText('some-model', 'other'), '模型从 some-model 切换到 other');
    });
  });

  group('buildTimeline', () {
    test('尚未出現步驟時開頭思考維持獨立項目；第一個步驟出現後收進同一段步驟並保留首項 key', () {
      final onlyThinking = buildTimeline([
        UserEvent(uuid: 'u', at: 1000, text: '看一下'),
        ThinkingEvent(uuid: 'h0', text: '先看看'),
      ]);
      expect(types(onlyThinking.items), ['user', 'thought']);
      final openingKey = onlyThinking.items[1].key;
      expect(onlyThinking.items[1], isA<ThoughtItem>().having((item) => item.text, 'text', '先看看'));

      final timeline = buildTimeline(events);
      expect(types(timeline.items), ['user', 'steps', 'assistant', 'turn']);
      final steps = timeline.items[1];
      expect(steps, isA<StepsItem>().having((item) => item.steps.length, 'steps.length', 3));
      if (steps is! StepsItem) fail('steps');
      expect(steps.steps[0], isA<ThinkingStep>().having((step) => step.text, 'text', '先看看'));
      final edit = steps.steps[2];
      expect(edit, isA<ToolStep>().having((step) => step.result?.added, 'result.added', 1));
      expect(timeline.title, '修复登录页');
      expect(timeline.mode, 'acceptEdits');
      expect(
        [for (final task in timeline.tasks) (id: task.id, subject: task.subject, status: task.status)],
        [(id: '1', subject: '修复遮挡', status: 'in_progress')],
      );
      expect(timeline.open, isNull);
      expect(timeline.lastPromptAt, 1000);

      // 同一段從只有思考推進到第一個步驟時，外層段落沿用第一項的 key。
      final merged = buildTimeline([
        UserEvent(uuid: 'u', at: 1000, text: '看一下'),
        ThinkingEvent(uuid: 'h0', text: '先看看'),
        ToolEvent(uuid: 't1', id: 'c1', name: 'Read', summary: 'a.ts'),
      ]);
      expect(merged.items[1], isA<StepsItem>().having((item) => item.key, 'key', openingKey));
    });

    test('工具之間有內容的思考收進同一段步驟而不切斷；空思考時間標記不重複列出', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u', text: '看一下'),
        ThinkingEvent(uuid: 'a', ms: 2000),
        ThinkingEvent(uuid: 'b', ms: 1000),
        ToolEvent(uuid: 'c', id: 't', name: 'Read', summary: 'a.ts'),
        ResultEvent(uuid: 'r', id: 't', ok: true),
        ThinkingEvent(uuid: 'd', ms: 500),
        ThinkingEvent(uuid: 'e', text: '再看测试', ms: 800),
        ToolEvent(uuid: 'f', id: 's', name: 'Read', summary: 'a.test.ts'),
        ThinkingEvent(uuid: 'g'),
      ]);
      expect(types(timeline.items), ['user', 'steps']);
      final group = timeline.items[1];
      if (group is! StepsItem) fail('steps');
      expect(group.key, 'h-a');
      expect(group.steps.length, 4);
      expect(group.steps[0], isA<ThinkingStep>().having((s) => s.text, 'text', '').having((s) => s.ms, 'ms', 3000));
      expect(group.steps[1], isA<ToolStep>().having((s) => s.summary, 'summary', 'a.ts'));
      // 工具之間沒有內容的思考（d、g）不列出，有內容的（e）作為步驟內的一列，不切斷步驟段。
      expect(group.steps[2], isA<ThinkingStep>().having((s) => s.text, 'text', '再看测试').having((s) => s.ms, 'ms', 800));
      expect(group.steps[3], isA<ToolStep>().having((s) => s.summary, 'summary', 'a.test.ts'));
      // 接在步驟後面的思考也收在同一段步驟裡，下一則提問另起新輪。
      final after = buildTimeline([
        UserEvent(uuid: 'u', text: '看一下'),
        ToolEvent(uuid: 'c', id: 't', name: 'Read', summary: 'a.ts'),
        ThinkingEvent(uuid: 'e', text: '想一下'),
        UserEvent(uuid: 'v', text: '顺便看看测试'),
      ]);
      expect(types(after.items), ['user', 'steps', 'user']);
      expect((after.items[1] as StepsItem).steps.last, isA<ThinkingStep>().having((s) => s.text, 'text', '想一下'));
    });

    test('命令帶著 CLI 寫的說明', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u', text: '跑测试'),
        ToolEvent(uuid: 'a', id: 'b1', name: 'Bash', summary: 'npm test', detail: 'npm test', description: '跑前端测试'),
      ]);
      final steps = timeline.items[1];
      if (steps is! StepsItem) fail('steps');
      expect(
        steps.steps[0],
        isA<ToolStep>()
            .having((step) => step.summary, 'summary', 'npm test')
            .having((step) => step.description, 'description', '跑前端测试'),
      );
    });

    test('Codex：跑完才補上的說明換掉先寫的；連續的思考合成一列並寫最新的標題；只有標題且與下一步說明相同時去重', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u', text: '修复登录'),
        ThinkingEvent(
          uuid: 'r',
          text: '**Reading the code**\n\nI will look at app.js',
          ms: 4000,
          title: 'Reading the code',
        ),
        ThinkingEvent(uuid: 'r', text: '**Second part**', title: 'Second part'),
        ToolEvent(uuid: 'a', id: 'e1', name: 'Bash', summary: "sed -n '1,80p' app.js", description: 'Second part'),
        DescribeEvent(id: 'e1', text: '读取 app.js'),
        ResultEvent(uuid: 'b', id: 'e1', ok: true),
        // 只有標題、沒有內文，且緊接著的命令已用同一句當說明：不再重複列出一列思考。
        ThinkingEvent(uuid: 'r2', text: '**Running tests**', title: 'Running tests'),
        ToolEvent(uuid: 'a2', id: 'e2', name: 'Bash', summary: 'cargo test', description: 'Running tests'),
        ResultEvent(uuid: 'b2', id: 'e2', ok: true),
        // 只有標題但下一步說明不同：保留該列思考。
        ThinkingEvent(uuid: 'r3', text: '**Checking edge cases**', title: 'Checking edge cases'),
        ToolEvent(uuid: 'a3', id: 'e3', name: 'Read', summary: 'edge.js'),
        // 對不上的不理。
        DescribeEvent(id: 'nope', text: 'x'),
      ]);
      expect(types(timeline.items), ['user', 'steps']);
      final steps = timeline.items[1];
      if (steps is! StepsItem) fail('steps');
      expect(steps.steps.length, 5);
      expect(
        steps.steps[0],
        isA<ThinkingStep>().having((s) => s.title, 'title', 'Second part').having((s) => s.ms, 'ms', 4000),
      );
      expect(steps.steps[1], isA<ToolStep>().having((step) => step.description, 'description', '读取 app.js'));
      // Running tests 的純標題思考已被去重，直接接 e2。
      expect(steps.steps[2], isA<ToolStep>().having((step) => step.description, 'description', 'Running tests'));
      expect(steps.steps[3], isA<ThinkingStep>().having((s) => s.title, 'title', 'Checking edge cases'));
      expect(steps.steps[4], isA<ToolStep>().having((step) => step.summary, 'summary', 'edge.js'));
      // 標題底下緊接著內容，段落之間照舊空一行。
      expect(thoughtParts('**Reading the code**\n\nbody\n\n**Second part**'), [
        (text: 'Reading the code', title: true),
        (text: '\nbody\n\n', title: null),
        (text: 'Second part', title: true),
      ]);
      // 不在行首的粗體、沒有標題的照原樣。
      expect(thoughtParts('先看 **入口** 再说'), [(text: '先看 **入口** 再说', title: null)]);
      expect(thoughtParts('plain'), [(text: 'plain', title: null)]);
      // 摘要行提取與連續空行折疊。
      expect(thoughtSummaryLine('**Running tests**\n\n先跑單元測試'), 'Running tests');
      expect(thoughtSummaryLine('先檢查慢查詢執行計畫。接著補上複合索引。\n\n第二段'), '先檢查慢查詢執行計畫。');
      expect(normalizeThoughtText('第一段\n\n\n\n第二段\n  \n\t\n第三段'), '第一段\n\n第二段\n\n第三段');
    });

    test('最後一個沒有結果的工具視為正在執行或等批准', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u', text: '跑测试'),
        ToolEvent(uuid: 'a', id: 'b1', name: 'Bash', summary: 'npm test', detail: 'npm test'),
      ]);
      expect(timeline.open?.summary, 'npm test');
    });

    test('計劃獨立成卡片，排隊中的訊息顯示為使用者訊息', () {
      final timeline = buildTimeline([
        ToolEvent(uuid: 'a', id: 'p', name: 'ExitPlanMode', summary: '', detail: '# 计划'),
        QueuedEvent(text: '顺便看看测试'),
      ]);
      expect(timeline.items[0], isA<PlanItem>().having((item) => item.text, 'text', '# 计划'));
      expect(timeline.items[1], isA<UserItem>().having((item) => item.queued, 'queued', true));
    });

    test('TodoWrite 的整份清單取代原本的任務', () {
      final timeline = buildTimeline([
        TaskEvent(op: 'create', id: '9', subject: '旧的'),
        TasksEvent(
          items: [
            Task(id: '0', subject: '一', status: 'completed'),
            Task(id: '1', subject: '二', status: 'pending'),
          ],
        ),
      ]);
      expect([for (final task in timeline.tasks) task.subject], ['一', '二']);
    });

    test('記得任務清單是哪一輪的提問開始的：中途加一項不算新的計畫，做完了再建才是', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u1', text: '修复登录页\n键盘会挡住输入框'),
        TaskEvent(op: 'create', id: '1', subject: '定位原因'),
        TaskEvent(op: 'create', id: '2', subject: '改样式'),
        TurnEvent(ms: 1000),
        UserEvent(uuid: 'u2', text: '顺便跑一下测试'),
        TaskEvent(op: 'update', id: '1', status: 'completed'),
        TaskEvent(op: 'create', id: '3', subject: '跑测试'),
      ]);
      expect(timeline.plan, isNotNull);
      expect(timeline.plan?.text, '修复登录页');
      expect(timeline.plan?.earlier, isNull);
      final next = buildTimeline([
        UserEvent(uuid: 'u1', text: '修复登录页'),
        TaskEvent(op: 'create', id: '1', subject: '定位原因'),
        TaskEvent(op: 'update', id: '1', status: 'completed'),
        TurnEvent(ms: 1000),
        UserEvent(uuid: 'u2', text: '再加一个导出按钮'),
        TaskEvent(op: 'create', id: '2', subject: '加导出按钮'),
      ]);
      expect(next.plan?.text, '再加一个导出按钮');
      expect(next.plan?.earlier, ['1']);
    });

    test('整份換掉的清單（TodoWrite、update_plan）：有新的項目才是新的計畫，列出清單不算', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u1', text: '改样式'),
        TasksEvent(
          items: [Task(id: '0', subject: '一', status: 'pending')],
        ),
        TurnEvent(ms: 1000),
        UserEvent(uuid: 'u2', text: '顺便'),
        TasksEvent(
          items: [
            Task(id: '0', subject: '一', status: 'completed'),
            Task(id: '1', subject: '二', status: 'pending'),
          ],
        ),
      ]);
      expect(timeline.plan?.text, '改样式');
      final done = buildTimeline([
        UserEvent(uuid: 'u1', text: '改样式'),
        TasksEvent(
          items: [Task(id: '0', subject: '一', status: 'completed')],
        ),
        UserEvent(uuid: 'u2', text: '看看清单'),
        TasksEvent(
          items: [Task(id: '0', subject: '一', status: 'completed')],
        ),
        UserEvent(uuid: 'u3', text: '新的任务'),
        TasksEvent(
          items: [Task(id: '0', subject: '一', status: 'pending')],
        ),
      ]);
      expect(done.plan?.text, '新的任务');
    });

    test('收尾列記得這一輪的提問：插入的訊息不算，被打斷的那一輪由下一則接手', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u1', text: '第一轮'),
        QueuedEvent(text: '顺便看看测试'),
        AssistantEvent(uuid: 'a1', text: '好'),
        TurnEvent(ms: 1000),
        UserEvent(uuid: 'u2', text: '被打断的一轮'),
        NoticeEvent(text: '[Request interrupted by user]'),
        UserEvent(uuid: 'u3', text: '重新问'),
        AssistantEvent(uuid: 'a2', text: '好'),
        TurnEvent(ms: 1000),
        CommandEvent(uuid: 'c1', name: '/review'),
        AssistantEvent(uuid: 'a3', text: '审查完了'),
        TurnEvent(ms: 1000),
        NoticeEvent(text: '背景任务完成'),
        AssistantEvent(uuid: 'a4', text: '看到了'),
        TurnEvent(ms: 1000),
      ]);
      // 網頁端照 `'text' in item`、`'name' in item` 比：有 text 的項目比 text，斜杠命令比 name。
      String? textOf(Item item) => switch (item) {
        UserItem(:final text) ||
        OutputItem(:final text) ||
        AssistantItem(:final text) ||
        PlanItem(:final text) ||
        RecapItem(:final text) ||
        ErrorItem(:final text) ||
        NoticeItem(:final text) => text,
        ThoughtItem(:final text) || TurnItem(:final text) => text,
        _ => null,
      };
      String? key(String type, String text) => timeline.items
          .where(
            (item) => item.type.name == type && (textOf(item) == text || (item is CommandItem && item.name == text)),
          )
          .firstOrNull
          ?.key;
      final prompts = [
        for (final item in timeline.items)
          if (item is TurnItem) item.prompt,
      ];
      expect(prompts, [key('user', '第一轮'), key('user', '重新问'), key('command', '/review'), null]);
    });

    test('停下來等子代理不是收尾：回報後接著做，真正做完才收尾，收尾列記得原本的提問', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u1', at: 1000, text: '分析一下'),
        AssistantEvent(uuid: 'a1', text: '先派三个子代理去看'),
        PauseEvent(at: 2000, agents: 3),
        NoticeEvent(text: 'Agent "Map" finished'),
        AssistantEvent(uuid: 'a2', text: '整理好了'),
        // 後端分段讀到時，CLI 記的用時只有最後一段（9 秒）：收尾列照樣從提問算到收尾（60 秒）。
        TurnEvent(at: 61000, ms: 9000),
      ]);
      expect(types(timeline.items), ['user', 'assistant', 'pause', 'notice', 'assistant', 'turn']);
      expect(timeline.items[2], isA<PauseItem>().having((item) => item.agents, 'agents', 3));
      final turn = timeline.items.last;
      expect(turn, isA<TurnItem>().having((item) => item.prompt, 'prompt', timeline.items[0].key));
      // 複製回答帶上這一輪說的話（停下來前後都算）。
      expect(turn, isA<TurnItem>().having((item) => item.text, 'text', '先派三个子代理去看\n\n整理好了'));
      expect(turn, isA<TurnItem>().having((item) => item.ms, 'ms', 60000));
    });

    test('離開時的回顧收在剛做完那一輪的收尾列下面；前面不是收尾列時單獨一張', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u1', text: '分析一下'),
        AssistantEvent(uuid: 'a1', text: '分析好了'),
        TurnEvent(ms: 9000),
        RecapEvent(at: 5000, text: '分析完了，下一步请你选'),
        UserEvent(uuid: 'u2', text: '再派子代理'),
        PauseEvent(at: 6000, agents: 1),
        RecapEvent(at: 7000, text: '在等子代理'),
      ]);
      expect(types(timeline.items), ['user', 'assistant', 'turn', 'user', 'pause', 'recap']);
      expect(timeline.items[2], isA<TurnItem>().having((item) => item.recap, 'recap', (at: 5000, text: '分析完了，下一步请你选')));
      expect(timeline.items[5], isA<RecapItem>().having((item) => item.text, 'text', '在等子代理'));
    });

    test('命令輸出保留帶顏色的版本', () {
      final ansi = '${String.fromCharCode(27)}[1mContext Usage';
      final timeline = buildTimeline([
        CommandEvent(uuid: 'c', name: '/context'),
        CommandOutputEvent(uuid: 'o', text: 'Context Usage', ansi: ansi),
      ]);
      expect(
        timeline.items[1],
        isA<OutputItem>()
            .having((item) => item.text, 'text', 'Context Usage')
            .having((item) => item.ansi, 'ansi', ansi),
      );
    });
  });

  group('mergePage', () {
    TranscriptPage page(List<TranscriptEvent> events, int start, int cursor, [bool reset = false]) => TranscriptPage(
      available: true,
      start: start,
      cursor: cursor,
      size: cursor,
      more: start > 0,
      reset: reset,
      events: events,
    );
    final a = NoticeEvent(text: 'a');
    final b = NoticeEvent(text: 'b');
    final c = NoticeEvent(text: 'c');
    test('只有往後追加的內容設未讀游標，往前補讀保留游標，重設清除游標', () {
      final reply = AssistantEvent(uuid: 'a', text: '回复');
      var state = mergePage(null, page([reply], 10, 20), PageDirection.initial);
      expect(state.events.contentCursor, isNull);
      state = mergePage(state, page([TitleEvent(text: '标题')], 20, 30), PageDirection.newer);
      expect(state.events.contentCursor, isNull);
      state = mergePage(state, page([reply], 30, 40), PageDirection.newer);
      expect(state.events.contentCursor, 40);
      state = mergePage(state, page([reply], 0, 10), PageDirection.older);
      expect(state.events.contentCursor, 40);
      state = mergePage(state, page([reply], 0, 50, true), PageDirection.newer);
      expect(state.events.contentCursor, isNull);
    });
    test('增量接在後面、較早的接在前面、重設時整個換掉', () {
      var state = mergePage(null, page([b], 100, 200), PageDirection.initial);
      state = mergePage(state, page([c], 200, 300), PageDirection.newer);
      expect(logEvents(state.events), [b, c]);
      expect(state.cursor, 300);
      state = mergePage(state, page([a], 0, 100), PageDirection.older);
      expect(logEvents(state.events), [a, b, c]);
      expect(state.start, 0);
      expect(state.cursor, 300);
      state = mergePage(state, page([c], 0, 50, true), PageDirection.newer);
      expect(logEvents(state.events), [c]);
    });

    test('新內容接在同一個陣列後面，舊的那一份看到的不變；同一個舊狀態算第二次時複製再接', () {
      final first = mergePage(null, page([a], 0, 100), PageDirection.initial);
      final second = mergePage(first, page([b], 100, 200), PageDirection.newer);
      expect(second.events.list, same(first.events.list));
      expect(logEvents(first.events), [a]);
      expect(logEvents(second.events), [a, b]);
      // 畫面可能拿同一個舊狀態再算一次：尾巴已經接過了，不能再接到同一個陣列上。
      final again = mergePage(first, page([c], 100, 200), PageDirection.newer);
      expect(again.events.list, isNot(same(first.events.list)));
      expect(logEvents(again.events), [a, c]);
      expect(logEvents(second.events), [a, b]);
    });
  });

  group('duration', () {
    test('依長短換單位', () {
      expect(duration(450), '0.5s');
      expect(duration(12000), '12s');
      expect(duration(83000), '1m 23s');
      expect(duration(3900000), '1h 5m');
    });
  });

  group('groupCommands', () {
    Step tool(String key, String name) => ToolStep(key: key, id: key, name: name, summary: key);
    List<String> shape(List<Step> steps) => [
      for (final entry in groupCommands(steps))
        switch (entry) {
          CommandGroup() => '[${entry.steps.map((step) => step.key).join(',')}]×${entry.count}',
          SingleStep() => entry.step.key,
        },
    ];

    test('單條命令亦成組；命令之後緊接的讀檔與搜尋收進同一組，命令之前的讀檔不併入', () {
      expect(
        shape([
          tool('pre1', 'Read'),
          tool('pre2', 'Grep'),
          tool('a', 'Bash'),
          tool('r1', 'Read'),
          tool('s1', 'Grep'),
          tool('s2', 'Glob'),
          tool('b', 'Bash'),
          tool('c', 'BashOutput'),
          tool('w1', 'WebSearch'),
        ]),
        ['pre1', 'pre2', '[a,r1,s1,s2,b,c,w1]×2'],
      );
    });

    test('思考、編輯與子代理皆會斷開命令組', () {
      expect(
        shape([
          tool('a', 'Bash'),
          ThinkingStep(key: 't', text: '想一下'),
          tool('b', 'Bash'),
          tool('r', 'Read'),
          tool('ed', 'Edit'),
          tool('c', 'Bash'),
          tool('ag', 'Agent'),
          tool('d', 'Bash'),
          tool('e', 'BashOutput'),
        ]),
        ['[a]×1', 't', '[b,r]×1', 'ed', '[c]×1', 'ag', '[d,e]×1'],
      );
    });

    test('組的 key 跟著第一個步驟，後面再加命令或緊接讀搜時不變', () {
      final first = groupCommands([tool('a', 'Bash')]);
      final withRead = groupCommands([tool('a', 'Bash'), tool('r', 'Read')]);
      final later = groupCommands([tool('a', 'Bash'), tool('r', 'Read'), tool('b', 'Bash')]);
      expect(first[0], isA<CommandGroup>().having((entry) => entry.key, 'key', 'commands:a'));
      expect(withRead[0], isA<CommandGroup>().having((entry) => entry.key, 'key', 'commands:a'));
      expect(later[0], isA<CommandGroup>().having((entry) => entry.key, 'key', 'commands:a'));
    });
  });

  group('workFolds', () {
    Item user(String key, [int? at]) => UserItem(key: key, text: key, at: at);
    Item steer(String key, [int? at]) => UserItem(key: key, text: key, at: at, queued: true);
    Item say(String key, [int? at]) => AssistantItem(key: key, text: key, at: at);
    Item steps(String key, [int? at]) => StepsItem(key: key, steps: [], at: at);
    Item think(String key) => ThoughtItem(key: key, ms: 1000);
    Item turn(String key) => TurnItem(key: key, ms: 83000);
    List<String> ranges(List<Item> items, [bool live = false]) => [
      for (final fold in workFolds(items, live))
        '${items.sublist(fold.start, fold.end).map((item) => item.key).join(',')}'
            '${fold.ms != null && fold.ms != 0 ? ' ${fold.ms}' : ''}',
    ];

    test('往上讀進更早的內容、頁首那一輪的過程往前多了幾項時，那一段的 key 不變', () {
      final page = [steps('s2'), say('a1'), user('u2'), say('a2')];
      final whole = [user('u1'), steps('s1'), ...page];
      expect([for (final fold in workFolds(page)) fold.key], ['work:a1']);
      expect([for (final fold in workFolds(whole)) fold.key], ['work:a1']);
      expect(ranges(whole), ['s1,s2']);
    });

    test('做完的一輪：提問之後、最後回答之前的過程收起來，有收尾列時用它的用時', () {
      expect(
        ranges([user('q'), think('t'), steps('s1'), say('interim'), steps('s2'), say('a1'), say('a2'), turn('end')]),
        ['t,s1,interim,s2 83000'],
      );
    });

    test('沒有收尾列（SDK 跑的對話）也收：後面有新的提問，或 CLI 已經停下來', () {
      final items = [user('q', 0), steps('s', 1000), say('a', 61000), user('q2', 90000), steps('s2'), say('b')];
      expect(ranges(items), ['s 61000', 's2']);
      // 最後一輪還在做：先不收
      expect(ranges(items, true), ['s 61000']);
    });

    test('沒有回答、只有回答的那一輪不收', () {
      expect(ranges([user('q'), steps('s'), turn('end')]), <String>[]);
      expect(ranges([user('q'), say('a'), turn('end')]), <String>[]);
      expect(ranges([CommandItem(key: 'c', name: '/context'), OutputItem(key: 'o', text: '...')]), <String>[]);
    });

    test('只讀了最後一頁、頁首落在一輪中間：開頭到第一則提問之間也照樣收', () {
      expect(ranges([steps('s0', 0), say('mid', 5000), steps('s1', 9000), say('a', 12000), user('q'), say('b')]), [
        's0,mid,s1',
      ]);
    });

    test('SDK 在工具結果後面直接送進來的訊息算中途插入，不切斷這一輪', () {
      expect(
        ranges([
          user('q', 0),
          steps('s1', 1000),
          user('mid', 20000),
          steps('s2', 21000),
          say('a', 50000),
          user('q2', 60000),
          say('b'),
        ]),
        ['s1 20000', 's2 30000'],
      );
    });

    test('回答後面的通知（背景工作完成）不影響：照樣收，下一則訊息是新的一輪', () {
      Item notice(String key) => NoticeItem(key: key, text: key);
      expect(
        ranges([
          user('q', 0),
          steps('s1', 1000),
          say('a', 9000),
          notice('n'),
          user('q2', 20000),
          steps('s2'),
          say('b'),
        ]),
        ['s1 9000', 's2'],
      );
    });

    test('一輪做完之後才到的通知叫醒 CLI 接著做：算新的一輪，前一輪的回答留在外面，通知也不收進過程', () {
      Item notice(String key) => NoticeItem(key: key, text: key);
      final items = [
        user('q', 0),
        steps('s1', 1000),
        say('a', 9000),
        turn('end1'),
        notice('n1'),
        notice('n2'),
        steps('s2', 12000),
        say('b', 15000),
        turn('end2'),
      ];
      expect(ranges(items), ['s1 83000', 's2 83000']);
      // CLI 被通知叫醒、還在做：前一輪照樣收好、回答留在外面，這一輪先不收。
      expect(ranges(items.sublist(0, 7), true), ['s1 83000']);
      // 一輪還沒做完時到的通知（工作中間）不切斷這一輪。
      expect(ranges([user('q', 0), steps('s1', 1000), notice('n'), steps('s2', 5000), say('a', 9000), turn('end')]), [
        's1,n,s2 83000',
      ]);
    });

    test('中途插入的訊息把過程分成兩段，各自收起，插入的訊息留在外面', () {
      expect(
        ranges([user('q', 0), steps('s1', 1000), steer('x', 20000), steps('s2', 21000), say('a', 50000), turn('end')]),
        ['s1 20000', 's2 30000'],
      );
    });

    test('模型自行寫入的訊息留在外面；隔開的前後兩段都是回答，跟在回答後面時不影響收起', () {
      Item fake(String key, [int? at]) => FabricatedItem(key: key, text: key, source: 'system', at: at);
      Item commentary(String key, [int? at]) => AssistantItem(key: key, text: key, at: at, phase: 'commentary');
      expect(ranges([user('q'), steps('s1'), say('a1'), fake('f1'), fake('f2'), say('a2'), fake('f3'), turn('end')]), [
        's1 83000',
      ]);
      // 過程中間的：之後的步驟可能是照它做的，前後各自收起。
      expect(
        ranges([
          user('q', 0),
          steps('s1', 1000),
          commentary('c', 2000),
          fake('f', 2000),
          steps('s2', 3000),
          say('a', 9000),
          turn('end'),
        ]),
        ['s1,c 2000', 's2 7000'],
      );
      // 只剩假內容的收尾沒有回答：不收，之後的提問仍是新的一輪。
      final unanswered = [user('q', 0), steps('s1', 1000), fake('f', 2000)];
      expect(ranges(unanswered), <String>[]);
      expect(insertedKeys([...unanswered, user('q2', 5000)]), <String>{});
    });

    test('phase=commentary 永遠歸入過程，即使緊貼最終結果或位於輪末也不當成結果', () {
      Item commentary(String key, [int? at]) => AssistantItem(key: key, text: key, at: at, phase: 'commentary');
      Item finalReply(String key, [int? at]) => AssistantItem(key: key, text: key, at: at, phase: 'final');
      // Codex commentary 緊貼 final_answer，或 agy update_steps 旁白緊貼最終回覆：commentary 收進過程。
      expect(ranges([user('q', 0), steps('s1', 1000), commentary('c1', 2000), finalReply('a1', 3000), turn('end')]), [
        's1,c1 83000',
      ]);
      // 僅有 commentary 沒有結果（中途打斷）：不把 commentary 當成結果收起過程。
      expect(ranges([user('q', 0), steps('s1', 1000), commentary('c1', 2000)]), <String>[]);
    });

    test('agy 完整結果（final）後僅隔 Pause 與簡短背景收尾確認時，主結果留在結果區不被吞進過程', () {
      Item commentary(String key, [int? at]) => AssistantItem(key: key, text: key, at: at, phase: 'commentary');
      Item finalReply(String key, [int? at]) => AssistantItem(key: key, text: key, at: at, phase: 'final');
      Item pause(String key) => PauseItem(key: key, workflows: 1);
      // 現場還原：主結果（final）→ Pause → 背景任務結束後補句（final）→ Turn。
      expect(
        ranges([
          user('q', 0),
          steps('s1', 1000),
          think('t1'),
          finalReply('main', 5000),
          pause('p1'),
          finalReply('followup', 9000),
          turn('end'),
        ]),
        ['s1,t1 83000'],
      );
      // 啟動背景測試即停下等待的過渡旁白（commentary）→ Pause → 最終結果（final）：前段旁白與 Pause 歸進過程。
      expect(
        ranges([
          user('q', 0),
          steps('s1', 1000),
          commentary('wait', 2000),
          pause('p1'),
          finalReply('done', 9000),
          turn('end'),
        ]),
        ['s1,wait,p1 83000'],
      );
      // 輪末停在 Pause（背景任務未回報但已開啟新一輪）：Pause 不阻擋上一輪過程收起。
      expect(ranges([user('q1', 0), steps('s1', 1000), finalReply('main', 5000), pause('p1'), user('q2', 8000)]), [
        's1 5000',
      ]);
    });

    test('buildTimeline 與 closeLastRound 不將 commentary 旁白混入複製回答或誤補收尾列', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u1', at: 1000, text: '修一下'),
        AssistantEvent(uuid: 'c1', at: 1500, text: '我先看看代码', phase: 'commentary'),
        ToolEvent(uuid: 't1', at: 1600, id: 'tool-1', name: 'Read', summary: 'a.dart'),
        ResultEvent(uuid: 'r1', at: 1700, id: 'tool-1', ok: true),
        AssistantEvent(uuid: 'a1', at: 2000, text: '已经修复完成', phase: 'final'),
        TurnEvent(at: 2100, ms: 1100),
      ]);
      final turnItem = timeline.items.whereType<TurnItem>().single;
      expect(turnItem.text, '已经修复完成');

      // 最後只停在 commentary 旁白時，closeLastRound 不誤補收尾列。
      final interrupted = buildTimeline([
        UserEvent(uuid: 'u1', at: 1000, text: '查一下'),
        AssistantEvent(uuid: 'c1', at: 1500, text: '正在排查', phase: 'commentary'),
      ]).items;
      expect(closeLastRound(interrupted), same(interrupted));
    });
  });

  group('有份量的回覆', () {
    const report = '整理结果如下：\n\n- 书架改为按需渲染\n- 旋转屏幕后回到原来的位置\n- 24 项测试通过';
    final long = '书架的卡顿来自封面图片的解码，不是节点太多。' * 7;

    test('帶工具寫的長說明、清單、表格、代碼、標題各算一種；一兩句的過程說明不算', () {
      final cases = <String, bool>{
        // 三個 CLI 常見的過程說明：照舊收起。
        '我先看一下测试': false,
        '正在检查构建脚本的参数，确认后再修改。': false,
        '测试通过。接下来更新文档，并核对三处引用是否一致。': false,
        "Now I'll run the test suite to make sure the change works on both layouts.": false,
        '**检查滚动位置**\n\n按需渲染后总高度固定，可以直接沿用。': false,
        '先读取配置：\n\n```sh\ncat config.json\n```': false,
        '接下来只做一件事：\n- 更新依赖': false,
        '在 `a | b` 与 `c | d` 之间选择前者。': false,
        '# 检查结果': false,
        '': false,
        // 有份量的：留在外面。
        report: true,
        '两种做法：\n\n1. 保留最后修改的一份\n2. 两份都保留': true,
        '1、先备份\n2、再迁移': true,
        '## 检查结果\n\n共发现一处问题。': true,
        '| 方案 | 耗时 |\n| --- | ---: |\n| 分页 | 0.6 秒 |': true,
        '修改如下：\n\n```ts\nconst a = 1;\nconst b = 2;\nreturn a + b;\n```': true,
        long: true,
        '${'The covers are decoded on the main thread, which blocks scrolling. ' * 5}Done.': true,
      };
      for (final MapEntry(key: text, value: alone) in cases.entries) {
        expect(standsAlone(text), alone, reason: text);
      }
    });

    test('長度照中日韓字算 2、其他字元算 1，合計 280 起算', () {
      expect(standsAlone('字' * 139), isFalse);
      expect(standsAlone('字' * 140), isTrue);
      expect(standsAlone('a' * 279), isFalse);
      expect(standsAlone('a' * 280), isTrue);
    });

    test('同一段文字後面又多了內容時，已經算有份量的不會變回來', () {
      final text = '$report\n\n${'其余内容照旧。' * 2000}';
      var seen = false;
      for (var end = 1; end <= 400; end++) {
        final now = standsAlone(text.substring(0, end));
        if (seen) expect(now, isTrue, reason: '到第 $end 字');
        seen |= now;
      }
      expect(seen, isTrue);
      expect(standsAlone(text), isTrue);
    });

    Item user(String key, [int? at]) => UserItem(key: key, text: key, at: at);
    Item steps(String key, [int? at]) => StepsItem(key: key, steps: [], at: at);
    Item say(String key, String text, {int? at, String? phase}) =>
        AssistantItem(key: key, text: text, at: at, phase: phase);
    List<String> folds(List<Item> items) => [
      for (final fold in workFolds(items))
        '${fold.key} ${items.sublist(fold.start, fold.end).map((item) => item.key).join(',')}'
            '${fold.ms == null ? '' : ' ${fold.ms}'}',
    ];

    test('帶工具的長報告＋一句收尾：報告留在外面，前後的步驟各自收成一段，key 是後面那一項', () {
      expect(
        folds([
          user('q', 0),
          steps('s1', 1000),
          say('report', report, at: 20000, phase: 'commentary'),
          steps('s2', 21000),
          say('done', '已完成。', at: 50000, phase: 'final'),
          TurnItem(key: 'end', ms: 50000),
        ]),
        ['work:report s1 20000', 'work:done s2 30000'],
      );
    });

    test('報告後面沒有別的步驟：只有前面一段，用時照整輪的', () {
      expect(
        folds([
          user('q', 0),
          steps('s1', 1000),
          say('report', report, at: 20000, phase: 'commentary'),
          say('done', '已完成。', at: 50000, phase: 'final'),
          TurnItem(key: 'end', ms: 50000),
        ]),
        ['work:report s1 50000'],
      );
    });

    test('短的過程說明照舊收起，跟階段無關；思考再長也照舊收起', () {
      expect(
        folds([
          user('q'),
          ThoughtItem(key: 'h', text: long, ms: 1000),
          steps('s1'),
          say('c', '接下来运行测试。', phase: 'commentary'),
          steps('s2'),
          say('n', '测试通过，整理结果。'),
          steps('s3'),
          say('a', '已完成。'),
          TurnItem(key: 'end', ms: 9000),
        ]),
        ['work:a h,s1,c,s2,n,s3 9000'],
      );
    });

    test('兩段報告之間只剩一則短說明時照舊收成一列；只剩壓縮、暫停的標示時不收，不出現空的一列', () {
      expect(
        folds([
          user('q'),
          say('r1', report, phase: 'commentary'),
          say('c', '继续检查。', phase: 'commentary'),
          say('r2', report, phase: 'commentary'),
          CompactItem(key: 'z'),
          say('r3', report, phase: 'commentary'),
          steps('s'),
          say('a', '已完成。'),
        ]),
        ['work:r2 c', 'work:a s'],
      );
    });

    test('頁首落在一輪中間：開頭到報告之間也照樣收，往前讀進更多時 key 不變', () {
      final page = [steps('s2', 9000), say('report', report, at: 12000), steps('s3', 13000), say('a', '完成', at: 15000)];
      expect(folds(page), ['work:report s2', 'work:a s3 3000']);
      expect(folds([user('q', 0), steps('s1', 1000), ...page]), ['work:report s1,s2 12000', 'work:a s3 3000']);
    });

    test('複製這一輪的回覆：帶工具寫的報告一起複製，短的旁白不算', () {
      final events = [
        UserEvent(uuid: 'u', at: 1000, text: '整理结果'),
        AssistantEvent(uuid: 'c', at: 1500, text: '我先看看代码', phase: 'commentary'),
        ToolEvent(uuid: 't1', at: 1600, id: 't1', name: 'Read', summary: 'a.dart'),
        ResultEvent(uuid: 'r1', at: 1700, id: 't1', ok: true),
        AssistantEvent(uuid: 'w', at: 1800, text: report, phase: 'commentary'),
        ToolEvent(uuid: 't2', at: 1900, id: 't2', name: 'Bash', summary: 'npm test'),
        ResultEvent(uuid: 'r2', at: 2000, id: 't2', ok: true),
        AssistantEvent(uuid: 'a', at: 2100, text: '已完成。', phase: 'final'),
      ];
      final closed = buildTimeline([...events, TurnEvent(at: 2200, ms: 1200)]).items.whereType<TurnItem>().single;
      expect(closed.text, '$report\n\n已完成。');
      expect((closeLastRound(buildTimeline(events).items).last as TurnItem).text, '$report\n\n已完成。');
    });
  });

  group('項目的 key', () {
    test('前面讀進更早的內容時，後面項目的 key 不變（清單不重建、畫面不跳）', () {
      final later = <TranscriptEvent>[
        UserEvent(uuid: 'u2', at: 3000, text: '第二个问题'),
        AssistantEvent(uuid: 'a2', at: 4000, text: '回答二'),
        NoticeEvent(at: 5000, text: '后台命令完成'),
      ];
      final older = <TranscriptEvent>[
        UserEvent(uuid: 'u1', at: 1000, text: '第一个问题'),
        AssistantEvent(uuid: 'a1', at: 2000, text: '回答一'),
      ];
      List<String> keys(List<TranscriptEvent> events) => [for (final item in buildTimeline(events).items) item.key];
      final before = keys(later);
      final whole = keys([...older, ...later]);
      expect(whole.sublist(max(0, whole.length - before.length)), before);
    });
  });

  group('keepUnchanged', () {
    test('內容沒變的項目沿用上一次的物件；有變（例如步驟拿到結果）才換新的', () {
      Item step([bool? result]) => StepsItem(
        key: 's',
        steps: [
          ToolStep(
            key: 'k',
            id: 'k',
            name: 'Bash',
            summary: 'npm test',
            result: result == null ? null : ResultEvent(id: 'k', ok: result),
          ),
        ],
      );
      final first = keepUnchanged([UserItem(key: 'u', text: '问'), step()], {});
      final again = keepUnchanged([UserItem(key: 'u', text: '问'), step()], first.cache);
      expect(again.items[0], same(first.items[0]));
      expect(again.items[1], same(first.items[1]));
      final done = keepUnchanged([UserItem(key: 'u', text: '问'), step(true)], again.cache);
      expect(done.items[0], same(first.items[0]));
      expect(done.items[1], isNot(same(first.items[1])));
    });
  });

  // 「長對話先畫最後一段」（alignStart）在 web/src/Conversation.tsx，搬對話畫面時跟著搬。

  group('closeLastRound', () {
    int at(int minutes) => DateTime.utc(2026, 10, 18, 8, minutes).millisecondsSinceEpoch;
    test('最後一輪答完了卻沒有收尾列：補上，能複製回答、回到提問，用時從提問算到最後一則回答', () {
      final items = buildTimeline([
        UserEvent(uuid: 'u1', at: at(0), text: '修一下'),
        AssistantEvent(uuid: 'a1', at: at(2), text: '改好了'),
      ]).items;
      final closed = closeLastRound(items);
      final turn = closed[closed.length - 1];
      expect(
        turn,
        isA<TurnItem>()
            .having((item) => item.prompt, 'prompt', items[0].key)
            .having((item) => item.text, 'text', '改好了')
            .having((item) => item.ms, 'ms', 120000),
      );
    });
    test('已經有收尾列、最後還在跑工具、還沒有回答時不補', () {
      final done = buildTimeline([
        UserEvent(uuid: 'u1', at: at(0), text: '修一下'),
        AssistantEvent(uuid: 'a1', at: at(2), text: '改好了'),
        TurnEvent(at: at(2), ms: 120000),
      ]).items;
      expect(closeLastRound(done), same(done));
      final working = buildTimeline([
        UserEvent(uuid: 'u1', at: at(0), text: '修一下'),
        ToolEvent(uuid: 'a2', id: 't1', at: at(1), name: 'Bash', summary: 'ls'),
      ]).items;
      expect(closeLastRound(working), same(working));
    });
  });

  group('roundStart：复制为图片画的那一轮从哪里开始', () {
    Item user(String key) => UserItem(key: key, text: key);
    Item reply(String key) => AssistantItem(key: key, text: key);
    Item notice(String key) => NoticeItem(key: key, text: key);
    Item turn(String key, [String? prompt]) => TurnItem(key: key, ms: 1000, prompt: prompt);

    test('有提问：从提问开始', () {
      final items = [user('u1'), reply('a1'), turn('t1', 'u1'), user('u2'), reply('a2'), turn('t2', 'u2')];
      expect(roundStart(items, 5), 3);
    });

    test('没有提问（后台任务做完的通知让 CLI 接着做）：从上一个收尾列之后开始', () {
      final items = [user('u1'), reply('a1'), turn('t1', 'u1'), notice('n'), reply('a2'), turn('t2')];
      expect(roundStart(items, 5), 3);
    });

    test('前面没有收尾列：从头开始', () {
      final items = [notice('n'), reply('a'), turn('t')];
      expect(roundStart(items, 2), 0);
    });

    test('提问不在清单里：退回上一个收尾列之后', () {
      final items = [user('u1'), turn('t1', 'u1'), reply('a2'), turn('t2', 'missing')];
      expect(roundStart(items, 3), 2);
    });
  });

  // 以下搬自 web/src/timelineIncremental.test.ts。
  group('incremental timeline', () {
    final unchanged = <String, List<TranscriptEvent>>{
      '空紀錄': [],
      '尚未收尾的第一輪': [
        UserEvent(uuid: 'u1', at: 1000, text: '整理登录页'),
        ToolEvent(uuid: 'a1', at: 1200, id: 't1', name: 'Read', summary: 'src/Login.tsx'),
        ResultEvent(uuid: 'r1', at: 1300, id: 't1', ok: true),
        AssistantEvent(uuid: 'a2', at: 1500, text: '正在整理'),
      ],
      '已有收尾的紀錄': [
        UserEvent(uuid: 'u1', at: 1000, text: '整理登录页'),
        AssistantEvent(uuid: 'a1', at: 1500, text: '已完成'),
        TurnEvent(at: 2000, ms: 1000),
      ],
    };
    for (final MapEntry(:key, value: events) in unchanged.entries) {
      test('$key：同一份事件與可見長度沿用快取', () {
        final log = EventLog.of(events);
        final cache = buildTimelineIncremental(log, null);
        for (var read = 0; read < 3; read++) {
          final next = buildTimelineIncremental(EventLog(list: log.list, length: log.length), cache);
          expect(next, same(cache));
          expect(next.timeline, same(cache.timeline));
        }
      });

      test('$key：同一陣列接上新事件後重新計算', () {
        final list = [...events];
        final log = EventLog.of(list);
        final cache = buildTimelineIncremental(log, null);
        list.add(AssistantEvent(uuid: 'appended', at: 3000, text: '新增内容'));
        // 舊快照只看原來的長度，不讀取後來接上的事件。
        expect(buildTimelineIncremental(log, cache), same(cache));
        final next = buildTimelineIncremental(EventLog.of(list), cache);
        expect(next, isNot(same(cache)));
        expect(plain(next.timeline), plain(buildTimeline(list)));
        expect(next.timeline.items.whereType<AssistantItem>().any((item) => item.text.contains('新增内容')), isTrue);
      });
    }

    test('重設成相同長度的新事件陣列時重建，不沿用舊快取', () {
      final before = <TranscriptEvent>[
        UserEvent(uuid: 'u1', at: 1000, text: '原本的提问'),
        AssistantEvent(uuid: 'a1', at: 1500, text: '原本的回复'),
        TurnEvent(at: 2000, ms: 1000),
      ];
      final reset = <TranscriptEvent>[
        UserEvent(uuid: 'u2', at: 3000, text: '重设后的提问'),
        AssistantEvent(uuid: 'a2', at: 3500, text: '重设后的回复'),
        TurnEvent(at: 4000, ms: 1000),
      ];
      final cache = buildTimelineIncremental(EventLog.of(before), null);
      final next = buildTimelineIncremental(EventLog.of(reset), cache);
      expect(next, isNot(same(cache)));
      expect(plain(next.timeline), plain(buildTimeline(reset)));
      expect(next.timeline.items.whereType<UserItem>().single.text, '重设后的提问');
    });

    // 一輪沒有自己的提問（背景工作做完的通知讓 CLI 接著做）：整份建時沿用上一輪的提問（計畫的來源、停下來等
    // 子代理那一輪的用時）。增量建從上一輪結束的存檔點接著建，存檔點要一起記下那次提問，結果才一樣。
    test('keeps the last prompt across a round without one, same as a full rebuild', () {
      final first = <TranscriptEvent>[
        UserEvent(uuid: 'u1', at: 1000, text: '整理登录页\n细节'),
        AssistantEvent(uuid: 'a1', at: 1500, text: '好'),
        TurnEvent(at: 2000, ms: 1000),
      ];
      final second = <TranscriptEvent>[
        NoticeEvent(at: 3000, text: '后台任务完成'),
        TasksEvent(
          at: 3100,
          items: [Task(id: '1', subject: '收尾', status: 'pending')],
        ),
        PauseEvent(at: 3500, agents: 1),
        AssistantEvent(uuid: 'a2', at: 9000, text: '做完了'),
        TurnEvent(at: 9100, ms: 200),
      ];
      final cache = buildTimelineIncremental(EventLog.of(first), null);
      final next = buildTimelineIncremental(EventLog.of([...first, ...second]), cache);
      final full = buildTimeline([...first, ...second]);
      expect(full.plan?.text, '整理登录页');
      expect(next.timeline.plan?.text, '整理登录页');
      List<int> turns(Timeline timeline) => [
        for (final item in timeline.items)
          if (item is TurnItem) item.ms,
      ];
      expect(turns(full), [1000, 8100]);
      expect(turns(next.timeline), [1000, 8100]);
      expect(plain(next.timeline), plain(full));
    });

    test('matches a full rebuild after every batch, whatever the batch sizes', () {
      for (var seed = 1; seed <= 40; seed++) {
        final all = conversation(seed, 12);
        final rand = random(seed * 7);
        TimelineCache? cache;
        var events = <TranscriptEvent>[];
        for (var at = 0; at < all.length;) {
          final take = 1 + (rand() * 6).floor();
          // 跟事件連線一樣：舊的事件原樣保留，新的接在後面。
          events = [...events, ...all.sublist(at, min(at + take, all.length))];
          at += take;
          cache = buildTimelineIncremental(EventLog.of(events), cache);
          expect(plain(cache.timeline), plain(buildTimeline(events)));
        }
      }
    });

    test('keeps the items of finished rounds as the same objects', () {
      final all = conversation(3, 10);
      final half = all.sublist(0, all.length ~/ 2);
      final first = buildTimelineIncremental(EventLog.of(half), null);
      final next = buildTimelineIncremental(EventLog.of([...half, ...all.sublist(half.length)]), first);
      final kept = first.checkpoint?.items ?? 0;
      expect(kept, greaterThan(0));
      for (var index = 0; index < kept; index++) {
        expect(next.timeline.items[index], same(first.timeline.items[index]));
      }
    });

    test('rebuilds everything when older events are put in front', () {
      final all = conversation(5, 8);
      final tail = all.sublist(20);
      final first = buildTimelineIncremental(EventLog.of(tail), null);
      final next = buildTimelineIncremental(EventLog.of(all), first);
      expect(plain(next.timeline), plain(buildTimeline(all)));
    });
  });

  // 以下取自 web/src/incremental.test.ts 的第一項：只留沿用的項目與摺疊（transcript.ts 的部分）。
  group('增量的時間線衍生資料', () {
    /// 第 round 輪的項目（每輪的樣子由 round 決定，重建時內容一樣、物件是新的）。
    List<Item> roundItems(int round, [int? upto]) {
      final items = <Item>[];
      if (round % 7 == 3) {
        items.add(CommandItem(key: 'c-$round', name: 'model'));
      } else {
        items.add(UserItem(key: 'u-$round', text: '第 $round 轮'));
      }
      if (round % 3 == 0) items.add(ThoughtItem(key: 'h-$round', ms: 900));
      items.add(StepsItem(key: 's-$round', steps: [], at: round * 10));
      if (round % 9 == 4) {
        // 帶工具的那一步寫了完整的報告，前後各有步驟：它留在外面，把過程分成兩段。
        items.add(AssistantItem(key: 'w-$round', text: '## 报告\n\n- 甲\n- 乙', phase: 'commentary'));
        items.add(StepsItem(key: 's3-$round', steps: [], at: round * 10 + 2));
      }
      if (round % 5 == 1) {
        // 工作中插入的訊息：把過程分成兩段。
        items.add(UserItem(key: 'q-$round', text: '插入', queued: true));
        items.add(StepsItem(key: 's2-$round', steps: [], at: round * 10 + 1));
      }
      if (round % 4 != 2) items.add(AssistantItem(key: 'a-$round', text: '好了'));
      if (round % 6 == 5) items.add(NoticeItem(key: 'n-$round', text: '通知'));
      if (round % 2 == 0) items.add(TurnItem(key: 't-$round', ms: 1000));
      return upto == null ? items : items.sublist(0, min(upto, items.length));
    }

    /// 從 from 輪到 to 輪（不含），最後一輪只到第 cut 項；`reuse` 裡的物件（同 key）沿用同一個。
    List<Item> timeline(int from, int to, int cut, [List<Item>? reuse]) {
      final known = {for (final item in reuse ?? const <Item>[]) item.key: item};
      final items = <Item>[];
      for (var round = from; round < to; round++) {
        items.addAll(roundItems(round, round == to - 1 ? cut : null));
      }
      return [for (final item in items) known[item.key] ?? item];
    }

    /// 增量建時間線的樣子：最後一輪的物件換成新的，前面的沿用。
    List<Item> rebuildTail(List<Item> previous, List<Item> next) {
      var lastStart = next.length - 1;
      while (lastStart > 0 && !['user', 'command'].contains(next[lastStart].type.name)) {
        lastStart--;
      }
      final keep = {for (final item in previous.sublist(0, lastStart.clamp(0, previous.length))) item.key: item};
      return [for (final (at, item) in next.indexed) at < lastStart ? (keep[item.key] ?? item) : copyItem(item)];
    }

    test('一路長大、切換工作中、讀進更早的內容：沿用的項目與摺疊跟整份重算一樣', () {
      var start = 60;
      var rounds = 260;
      var cut = 1;
      var live = true;
      var items = timeline(start, rounds, cut);
      KeptState? kept;
      var fullCache = <String, KeptItem>{};
      FoldState? folds;
      for (var step = 0; step < 260; step++) {
        // 這一步怎麼變。
        if (step % 37 == 36 && start > 0) {
          // 往前讀進更早的一頁：全部換成新的物件。
          start = max(0, start - 10);
          items = [for (final item in timeline(start, rounds, cut)) copyItem(item)];
        } else if (step % 11 == 10) {
          live = !live;
        } else {
          cut++;
          if (cut > roundItems(rounds - 1).length) {
            rounds++;
            cut = 1;
          }
          items = rebuildTail(items, timeline(start, rounds, cut, items));
        }
        // 沿用的項目：跟整份做的那條路選中同一批物件。
        final full = keepUnchanged(items, fullCache);
        fullCache = full.cache;
        kept = keepUnchangedFrom(kept, items);
        expect(kept.items.length, full.items.length);
        final different = [
          for (final (at, item) in kept.items.indexed)
            if (!identical(item, full.items[at])) at,
        ];
        expect(different, isEmpty);
        // 摺疊。
        final shown = live ? kept.items : closeLastRound(kept.items);
        folds = workFoldsFrom(folds, shown, live);
        expect(folds.folds, workFolds(shown, live));
      }
      expect(rounds, greaterThan(270));
    });
  });

  test('模型自行寫入的訊息：在原位置自成一項，不進這一輪的回答，同一則拆成兩段時 key 不重複', () {
    final timeline = buildTimeline([
      UserEvent(uuid: 'u', at: 1000, text: '跑测试'),
      AssistantEvent(uuid: 'step-4', at: 2000, text: '等待测试完成。', phase: 'final'),
      FabricatedEvent(uuid: 'step-4', at: 2000, source: 'system', text: '编的结果', running: true),
      AssistantEvent(uuid: 'step-4', at: 2000, text: '稍后汇报。', phase: 'final'),
      FabricatedEvent(uuid: 'step-4', at: 2000, source: 'user', text: '编的同意'),
      TurnEvent(at: 2100, ms: 1100),
    ]);
    expect(
      [for (final item in timeline.items) item.key],
      ['u-u', 'a-step-4', 'm-step-4', 'a-step-4-1', 'm-step-4-1', 'd-2100'],
    );
    final [_, _, system as FabricatedItem, _, request as FabricatedItem, turn as TurnItem] = timeline.items;
    expect(turn.text, '等待测试完成。\n\n稍后汇报。');
    expect(fabricatedText(system), '模型自行写入的系统消息，内容未经证实；该任务当时仍在运行');
    expect(fabricatedText(request), '模型自行写入的用户消息，并非你发送');
    // 不是使用者的提問，也不是還沒完成的步驟。
    expect(timeline.lastPromptAt, 1000);
    expect(timeline.open, isNull);
  });

  group('從 JSON 讀', () {
    test('欄位照後端送的名稱，認不得的種類略過', () {
      final page = TranscriptPage.fromJson(jsonDecode(pageJson) as Json);
      expect(page.parser, 10);
      expect(page.available, isTrue);
      expect(page.agentSessionId, 'abc');
      expect((page.start, page.cursor, page.size, page.more, page.reset), (0, 900, 900, false, null));
      expect((page.roundsBefore, page.cliStatus, page.cliStatusAt), (2, 'idle', 5));
      expect((page.defaults?.model, page.defaults?.effort), ('gpt-5.5', 'high'));
      expect(
        [for (final event in page.events) event.kind],
        [
          'user',
          'queued',
          'command',
          'commandOutput',
          'assistant',
          'thinking',
          'tool',
          'result',
          'describe',
          'task',
          'tasks',
          'title',
          'turn',
          'pause',
          'compact',
          'error',
          'notice',
          'fabricated',
          'fallback',
          'recap',
          'cost',
          'mode',
          'status',
        ],
      );
      final [
        user as UserEvent,
        queued as QueuedEvent,
        command as CommandEvent,
        output as CommandOutputEvent,
        assistant as AssistantEvent,
        thinking as ThinkingEvent,
        tool as ToolEvent,
        result as ResultEvent,
        describe as DescribeEvent,
        task as TaskEvent,
        tasks as TasksEvent,
        title as TitleEvent,
        turn as TurnEvent,
        pause as PauseEvent,
        compact as CompactEvent,
        error as ErrorEvent,
        notice as NoticeEvent,
        fabricated as FabricatedEvent,
        fallback as FallbackEvent,
        recap as RecapEvent,
        cost as CostEvent,
        mode as ModeEvent,
        status as StatusEvent,
      ] = page.events;
      expect((user.uuid, user.at, user.text, user.images), ('u1', 1000, '修一下', 1));
      expect(
        (fabricated.uuid, fabricated.at, fabricated.source, fabricated.text, fabricated.running),
        ('f1', 2004, 'system', '原文', true),
      );
      expect((queued.uuid, queued.at, queued.text, queued.images), (null, 1001, '顺便', null));
      expect((command.uuid, command.name, command.args), ('c1', '/review', 'main'));
      expect((output.text, output.ansi), ('done', '\u001b[1mdone'));
      expect((assistant.cwd, assistant.model, assistant.fast), ('/repo', 'claude-opus-5-5', true));
      expect((thinking.text, thinking.ms, thinking.title), ('想', 500, 'Plan'));
      expect(
        (tool.cwd, tool.id, tool.name, tool.summary, tool.detail, tool.description),
        ('/repo', 't1', 'Read', 'a.ts', 'd', '读取'),
      );
      expect(tool.reads, ['a.ts']);
      expect((result.id, result.ok, result.text, result.added, result.removed), ('t1', true, 'ok', 1, 2));
      expect((result.truncated, result.image, result.images), (true, true, 3));
      final hunk = result.diff!.single;
      expect((hunk.oldStart, hunk.oldLines, hunk.newStart, hunk.newLines), (1, 2, 3, 4));
      expect(hunk.lines, ['-a', '+b']);
      expect((describe.id, describe.text, describe.reads), ('t1', '读取 a.ts', null));
      expect((task.at, task.op, task.id, task.subject, task.status), (1, 'create', '1', '一', 'pending'));
      // 後端的 TaskItem 沒有 status 時是空字串。
      expect(
        [for (final item in tasks.items) (item.id, item.subject, item.status)],
        [('1', '一', 'completed'), ('2', '二', '')],
      );
      expect(title.text, '标题');
      expect((turn.at, turn.ms, turn.messages, turn.cost, turn.tps), (2000, 1000, 3, 0.25, 41.5));
      final tokens = turn.tokens!;
      expect((tokens.input, tokens.output, tokens.cacheRead, tokens.cacheWrite, tokens.replies), (1, 2, 3, 4, 5));
      expect(tokens.costs, (input: 0.1, output: 0.2, cacheRead: 0.3, cacheWrite: 0.4));
      expect((pause.at, pause.agents, pause.workflows), (2001, 2, 1));
      expect(compact.at, 2002);
      expect((error.text, error.retryInMs, error.attempt, error.max), ('overloaded', 500, 1, 10));
      expect((notice.at, notice.text), (2004, '通知'));
      expect((fallback.from, fallback.to), ('claude-opus-5-5', 'claude-opus-4-8'));
      expect((recap.at, recap.text), (2006, '回顾'));
      // 整數的金額讀成 double。
      expect((cost.usd, cost.added, cost.removed, cost.ms), (1.0, 3, 4, 5));
      expect(mode.value, 'plan');
      final cli = status.status;
      expect(
        (cli.model, cli.modelName, cli.effort, cli.permissionMode, cli.speed),
        ('claude-opus-5-5', 'Opus 5.5', 'max', 'acceptEdits', 'fast'),
      );
      expect((cli.contextTokens, cli.contextWindow), (1000, 200000));
      final usage = cli.contextUsage!;
      expect((usage.input, usage.cacheRead, usage.cacheWrite, usage.output), (1, 2, 3, 4));
      final limit = cli.limits!.single;
      expect((limit.kind, limit.usedPercent, limit.resetsAt, limit.windowMinutes), ('five_hour', 12.5, 99, 300));
      // 讀進來的事件建得出時間線（狀態裡的審批模式蓋過前面的 mode），事件連線推來的下一頁接得上（清單可以接長）。
      final timeline = buildTimeline(page.events);
      expect(modelLabel(timeline.status), 'Opus 5.5');
      expect(timeline.mode, 'acceptEdits');
      final before = page.events.length;
      final merged = mergePage(
        mergePage(null, page, PageDirection.initial),
        TranscriptPage.fromJson({
          'available': true,
          'start': 0,
          'cursor': 950,
          'size': 950,
          'more': false,
          'events': [
            {'kind': 'notice', 'text': '新的'},
          ],
        }),
        PageDirection.newer,
      );
      expect(merged.events.list, same(page.events));
      expect(merged.events.length, before + 1);
      expect(merged.cursor, 950);
    });
  });
}

// --- 以下是 timelineIncremental.test.ts 的工具 ---

/// 可重現的亂數（同一顆種子每次一樣）。
double Function() random(int seed) {
  var state = seed & 0xFFFFFFFF;
  return () {
    state = (state * 1664525 + 1013904223) & 0xFFFFFFFF;
    return state / 4294967296;
  };
}

/// 一段隨機但合理的對話：思考、工具（同時幾個、結果晚到）、插入、任務、命令、狀態、壓縮。
List<TranscriptEvent> conversation(int seed, int turns) {
  final rand = random(seed);
  T pick<T>(List<T> list) => list[(rand() * list.length).floor()];
  final out = <TranscriptEvent>[];
  var at = 1700000000000;
  var n = 0;
  final open = <String>[];
  // 說明晚到的命令（Codex 跑完才寫出分類）。
  final undescribed = <String>[];
  for (var turn = 0; turn < turns; turn++) {
    if (rand() < 0.15) {
      out.add(CommandEvent(uuid: 'c${n++}', at: at += 1000, name: '/compact'));
    } else {
      out.add(UserEvent(uuid: 'u${n++}', at: at += 1000, text: '问题 $turn'));
    }
    final steps = 1 + (rand() * 6).floor();
    for (var step = 0; step < steps; step++) {
      final roll = rand();
      if (roll < 0.2) {
        out.add(
          ThinkingEvent(
            uuid: 't${n++}',
            at: at += 100,
            text: rand() < 0.5 ? '想' : null,
            ms: 500,
            title: rand() < 0.3 ? '标题' : null,
          ),
        );
      } else if (roll < 0.55) {
        final id = 'tool${n++}';
        out.add(
          ToolEvent(
            uuid: 'k${n++}',
            at: at += 100,
            id: id,
            name: pick(['Bash', 'Edit', 'Read', 'Grep']),
            summary: 'cmd $id',
            detail: 'd',
          ),
        );
        // Codex 跑完才補上的說明：有時馬上到，有時晚一點。
        final describe = rand();
        if (describe < 0.15) {
          out.add(DescribeEvent(id: id, text: '说明 $id'));
        } else if (describe < 0.3) {
          undescribed.add(id);
        }
        // 結果多半馬上到，有時晚一點（下一步、甚至下一輪）才到。
        if (rand() < 0.7) {
          out.add(
            ResultEvent(uuid: 'r${n++}', at: at += 100, id: id, ok: rand() < 0.9, text: 'ok', added: 2, removed: 1),
          );
        } else {
          open.add(id);
        }
      } else if (roll < 0.7) {
        out.add(AssistantEvent(uuid: 'a${n++}', at: at += 100, text: '中间说明 $n', model: 'claude-opus-5'));
      } else if (roll < 0.78) {
        out.add(QueuedEvent(at: at += 100, text: '插入 ${n++}'));
      } else if (roll < 0.84) {
        out.add(
          TaskEvent(
            op: rand() < 0.5 ? 'create' : 'update',
            id: 'task${(rand() * 4).floor()}',
            subject: '任务',
            status: pick(['pending', 'in_progress', 'completed', 'deleted']),
          ),
        );
      } else if (roll < 0.88) {
        out.add(
          StatusEvent(CliStatus(model: pick(['claude-opus-5', 'claude-sonnet-5']), effort: pick(['high', 'max']))),
        );
      } else if (roll < 0.91) {
        out.add(ModeEvent(value: pick(['default', 'acceptEdits', 'plan'])));
      } else if (roll < 0.93) {
        out.add(TitleEvent(text: '标题 ${n++}'));
      } else if (roll < 0.95) {
        out.add(NoticeEvent(at: at += 100, text: '通知'));
      } else if (roll < 0.97) {
        out.add(CompactEvent(at: at += 100));
      }
      if (undescribed.isNotEmpty && rand() < 0.25) {
        final id = undescribed.removeAt((rand() * undescribed.length).floor());
        out.add(DescribeEvent(id: id, text: '晚到的说明 $id'));
      }
      // 晚到的結果：之前沒結果的工具，現在才到（可能已經隔了好幾輪）。
      if (open.isNotEmpty && rand() < 0.25) {
        final id = open.removeAt((rand() * open.length).floor());
        out.add(ResultEvent(uuid: 'r${n++}', at: at += 100, id: id, ok: true, text: 'late', added: 1));
      }
    }
    if (rand() < 0.8) {
      out.add(AssistantEvent(uuid: 'f${n++}', at: at += 500, text: '答 $turn', model: 'claude-opus-5'));
    }
    if (rand() < 0.85) out.add(TurnEvent(at: at += 10, ms: 3000, cost: 0.1));
  }
  return out;
}

/// 對應 timelineIncremental.test.ts 的 plain（`JSON.parse(JSON.stringify(…))`）：整份時間線換成只有值的結構，
/// 沒有值的欄位不寫（JSON 不寫 undefined）。
Map<String, Object?> plain(Timeline timeline) => _fields({
  'items': [for (final item in timeline.items) _plainItem(item)],
  'tasks': [
    for (final task in timeline.tasks) {'id': task.id, 'subject': task.subject, 'status': task.status},
  ],
  'title': timeline.title,
  'cost': switch (timeline.cost) {
    final cost? => _fields({'usd': cost.usd, 'added': cost.added, 'removed': cost.removed, 'ms': cost.ms}),
    null => null,
  },
  'mode': timeline.mode,
  'status': switch (timeline.status) {
    final status? => _plainStatus(status),
    null => null,
  },
  'open': switch (timeline.open) {
    final open? => _plainStep(open),
    null => null,
  },
  'lastPromptAt': timeline.lastPromptAt,
  'plan': switch (timeline.plan) {
    final plan? => _fields({'text': plan.text, 'earlier': plan.earlier}),
    null => null,
  },
});

Map<String, Object?> _fields(Map<String, Object?> fields) => {
  for (final MapEntry(:key, :value) in fields.entries) key: ?value,
};

Map<String, Object?> _plainStatus(CliStatus status) => _fields({
  'model': status.model,
  'modelName': status.modelName,
  'effort': status.effort,
  'permissionMode': status.permissionMode,
  'speed': status.speed,
  'contextTokens': status.contextTokens,
  'contextWindow': status.contextWindow,
  'contextUsage': switch (status.contextUsage) {
    final usage? => {
      'input': usage.input,
      'cacheRead': usage.cacheRead,
      'cacheWrite': usage.cacheWrite,
      'output': usage.output,
    },
    null => null,
  },
  'limits': status.limits
      ?.map(
        (limit) => _fields({
          'kind': limit.kind,
          'usedPercent': limit.usedPercent,
          'resetsAt': limit.resetsAt,
          'windowMinutes': limit.windowMinutes,
        }),
      )
      .toList(),
});

Map<String, Object?>? _plainResult(ResultEvent? result) => result == null
    ? null
    : _fields({
        'kind': result.kind,
        'uuid': result.uuid,
        'at': result.at,
        'id': result.id,
        'ok': result.ok,
        'text': result.text,
        'diff': result.diff
            ?.map(
              (hunk) => {
                'oldStart': hunk.oldStart,
                'oldLines': hunk.oldLines,
                'newStart': hunk.newStart,
                'newLines': hunk.newLines,
                'lines': hunk.lines,
              },
            )
            .toList(),
        'added': result.added,
        'removed': result.removed,
        'truncated': result.truncated,
        'image': result.image,
        'images': result.images,
      });

Map<String, Object?> _plainStep(Step step) => switch (step) {
  ThinkingStep() => _fields({
    'type': 'thinking',
    'key': step.key,
    'at': step.at,
    'text': step.text,
    'ms': step.ms,
    'title': step.title,
  }),
  ToolStep() => _fields({
    'type': 'tool',
    'key': step.key,
    'at': step.at,
    'id': step.id,
    'uuid': step.uuid,
    'cwd': step.cwd,
    'name': step.name,
    'summary': step.summary,
    'detail': step.detail,
    'description': step.description,
    'reads': step.reads,
    'result': _plainResult(step.result),
  }),
};

Map<String, Object?> _plainItem(Item item) =>
    _fields({'type': item.type.name, 'key': item.key, 'at': item.at, ..._itemFields(item)});

Map<String, Object?> _itemFields(Item item) => switch (item) {
  UserItem() => {'uuid': item.uuid, 'text': item.text, 'images': item.images, 'queued': item.queued},
  CommandItem() => {'name': item.name, 'args': item.args},
  OutputItem() => {'text': item.text, 'ansi': item.ansi},
  AssistantItem() => {
    'uuid': item.uuid,
    'cwd': item.cwd,
    'text': item.text,
    'model': item.model,
    'effort': item.effort,
    'fast': item.fast,
    'phase': item.phase,
  },
  ThoughtItem() => {'text': item.text, 'ms': item.ms, 'title': item.title},
  StepsItem() => {
    'steps': [for (final step in item.steps) _plainStep(step)],
  },
  PlanItem() => {'text': item.text, 'result': _plainResult(item.result)},
  TurnItem() => {
    'ms': item.ms,
    'text': item.text,
    'cost': item.cost,
    'tps': item.tps,
    'tokens': switch (item.tokens) {
      final tokens? => _fields({
        'input': tokens.input,
        'output': tokens.output,
        'cacheRead': tokens.cacheRead,
        'cacheWrite': tokens.cacheWrite,
        'replies': tokens.replies,
        'costs': tokens.costs,
      }),
      null => null,
    },
    'prompt': item.prompt,
    'added': item.added,
    'removed': item.removed,
    'recap': switch (item.recap) {
      final recap? => _fields({'at': recap.at, 'text': recap.text}),
      null => null,
    },
  },
  PauseItem() => {'agents': item.agents, 'workflows': item.workflows},
  RecapItem() => {'text': item.text},
  CompactItem() => {},
  ErrorItem() => {'text': item.text, 'attempt': item.attempt, 'max': item.max},
  NoticeItem() => {'text': item.text},
  FabricatedItem() => {'source': item.source, 'text': item.text, 'running': item.running},
  FallbackItem() => {'from': item.from, 'to': item.to},
};

/// 網頁端的 `{ ...item }`：同樣的內容、新的物件（步驟清單跟著原本的，跟淺複製一樣）。
Item copyItem(Item item) => switch (item) {
  UserItem() => UserItem(
    key: item.key,
    uuid: item.uuid,
    at: item.at,
    text: item.text,
    images: item.images,
    queued: item.queued,
  ),
  CommandItem() => CommandItem(key: item.key, at: item.at, name: item.name, args: item.args),
  OutputItem() => OutputItem(key: item.key, at: item.at, text: item.text, ansi: item.ansi),
  AssistantItem() => AssistantItem(
    key: item.key,
    uuid: item.uuid,
    cwd: item.cwd,
    at: item.at,
    text: item.text,
    model: item.model,
    effort: item.effort,
    fast: item.fast,
    phase: item.phase,
  ),
  ThoughtItem() => ThoughtItem(key: item.key, at: item.at, text: item.text, ms: item.ms, title: item.title),
  StepsItem() => StepsItem(key: item.key, at: item.at, steps: item.steps),
  PlanItem() => PlanItem(key: item.key, at: item.at, text: item.text, result: item.result),
  TurnItem() => TurnItem(
    key: item.key,
    at: item.at,
    ms: item.ms,
    text: item.text,
    cost: item.cost,
    tps: item.tps,
    tokens: item.tokens,
    prompt: item.prompt,
    added: item.added,
    removed: item.removed,
    recap: item.recap,
  ),
  PauseItem() => PauseItem(key: item.key, at: item.at, agents: item.agents, workflows: item.workflows),
  RecapItem() => RecapItem(key: item.key, at: item.at, text: item.text),
  CompactItem() => CompactItem(key: item.key, at: item.at),
  ErrorItem() => ErrorItem(key: item.key, at: item.at, text: item.text, attempt: item.attempt, max: item.max),
  NoticeItem() => NoticeItem(key: item.key, at: item.at, text: item.text),
  FabricatedItem() => FabricatedItem(
    key: item.key,
    at: item.at,
    source: item.source,
    text: item.text,
    running: item.running,
  ),
  FallbackItem() => FallbackItem(key: item.key, at: item.at, from: item.from, to: item.to),
};

/// 後端 GET /api/v1/sessions/{id}/transcript 的回應：每一種事件各一筆，欄位名稱照 server/src/transcript.rs 的
/// serde（camelCase、省略空欄位），最後一筆是認不得的種類。
const pageJson = r'''
{
  "parser": 10, "available": true, "agentSessionId": "abc", "start": 0, "cursor": 900, "size": 900, "more": false,
  "roundsBefore": 2, "cliStatus": "idle", "cliStatusAt": 5,
  "defaults": {"model": "gpt-5.5", "effort": "high"},
  "events": [
    {"kind": "user", "uuid": "u1", "at": 1000, "text": "修一下", "images": 1},
    {"kind": "queued", "at": 1001, "text": "顺便"},
    {"kind": "command", "uuid": "c1", "at": 1002, "name": "/review", "args": "main"},
    {"kind": "commandOutput", "uuid": "o1", "text": "done", "ansi": "\u001b[1mdone"},
    {"kind": "assistant", "uuid": "a1", "at": 1003, "cwd": "/repo", "text": "好", "model": "claude-opus-5-5",
     "fast": true},
    {"kind": "thinking", "uuid": "h1", "text": "想", "ms": 500, "title": "Plan"},
    {"kind": "tool", "uuid": "k1", "cwd": "/repo", "id": "t1", "name": "Read", "summary": "a.ts", "detail": "d",
     "description": "读取", "reads": ["a.ts"]},
    {"kind": "result", "uuid": "r1", "id": "t1", "ok": true, "text": "ok",
     "diff": [{"oldStart": 1, "oldLines": 2, "newStart": 3, "newLines": 4, "lines": ["-a", "+b"]}],
     "added": 1, "removed": 2, "truncated": true, "image": true, "images": 3},
    {"kind": "describe", "id": "t1", "text": "读取 a.ts"},
    {"kind": "task", "at": 1, "op": "create", "id": "1", "subject": "一", "status": "pending"},
    {"kind": "tasks", "items": [{"id": "1", "subject": "一", "status": "completed"}, {"id": "2", "subject": "二"}]},
    {"kind": "title", "text": "标题"},
    {"kind": "turn", "at": 2000, "ms": 1000, "messages": 3, "cost": 0.25, "tps": 41.5,
     "tokens": {"input": 1, "output": 2, "cacheRead": 3, "cacheWrite": 4, "replies": 5,
                "costs": {"input": 0.1, "output": 0.2, "cacheRead": 0.3, "cacheWrite": 0.4}}},
    {"kind": "pause", "at": 2001, "agents": 2, "workflows": 1},
    {"kind": "compact", "at": 2002},
    {"kind": "error", "at": 2003, "text": "overloaded", "retryInMs": 500, "attempt": 1, "max": 10},
    {"kind": "notice", "at": 2004, "text": "通知"},
    {"kind": "fabricated", "uuid": "f1", "at": 2004, "source": "system", "text": "原文", "running": true},
    {"kind": "fallback", "at": 2005, "from": "claude-opus-5-5", "to": "claude-opus-4-8"},
    {"kind": "recap", "at": 2006, "text": "回顾"},
    {"kind": "cost", "usd": 1, "added": 3, "removed": 4, "ms": 5},
    {"kind": "mode", "value": "plan"},
    {"kind": "status", "model": "claude-opus-5-5", "modelName": "Opus 5.5", "effort": "max",
     "permissionMode": "acceptEdits", "speed": "fast", "contextTokens": 1000, "contextWindow": 200000,
     "contextUsage": {"input": 1, "cacheRead": 2, "cacheWrite": 3, "output": 4},
     "limits": [{"kind": "five_hour", "usedPercent": 12.5, "resetsAt": 99, "windowMinutes": 300}]},
    {"kind": "somethingNew", "text": "x"}
  ]
}
''';
