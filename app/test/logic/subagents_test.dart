// 子代理（logic/subagents.dart）：清單的一項怎麼讀、卡片上的名稱、跑了多久、對不上紀錄時的狀態。
// 網頁端 web/src/subagents.ts 的這幾個函式沒有測試，照網頁端的寫法另外寫。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';

Subagent agent({String type = 'Explore', String? nickname, int? startedAt, int? updatedAt, String state = 'running'}) =>
    Subagent.fromJson({
      'id': 'a',
      'agentType': type,
      'description': '查一下',
      'tools': 3,
      'state': state,
      'startedAt': ?startedAt,
      'updatedAt': ?updatedAt,
      'nickname': ?nickname,
    });

ToolStep step({ResultEvent? result}) =>
    ToolStep(key: 'k', id: 't1', name: 'Agent', summary: '查第 1 部分')..result = result;

void main() {
  test('讀清單的一項：狀態、工具次數、對上的工具呼叫', () {
    final item = Subagent.fromJson({
      'id': 'x1',
      'toolUseId': 'toolu_1',
      'agentType': 'Plan',
      'description': '规划',
      'background': true,
      'startedAt': 10,
      'updatedAt': 20,
      'tools': 7,
      'state': 'done',
      'cli': 'claude',
    });
    expect(
      [item.id, item.toolUseId, item.agentType, item.background, item.tools, item.state],
      ['x1', 'toolu_1', 'Plan', true, 7, SubagentState.done],
    );
    // 不認得的狀態當成中斷。
    expect(Subagent.fromJson({'id': 'y', 'state': 'weird'}).state, SubagentState.stopped);
  });

  test('名稱：一般用途寫「通用」，Codex 與 Antigravity 有名字或角色的寫「名字 · 類型」', () {
    expect(agentTitle(agent(type: 'general-purpose')), '通用');
    expect(agentTitle(agent(type: 'default')), '通用');
    expect(agentTitle(agent(type: 'self')), '通用');
    expect(agentTitle(agent(type: 'Explore')), 'Explore');
    expect(agentTitle(agent(type: 'default', nickname: 'Heisenberg')), 'Heisenberg · 通用');
    expect(agentTitle(agent(type: 'research', nickname: 'Codebase Researcher')), 'Codebase Researcher · research');
    expect(agentTitle(agent(type: 'self', nickname: 'Worker')), 'Worker · 通用');
    expect(subagentStateLabel[SubagentState.stopped], '中断');
  });

  test('跑了多久：還在跑的算到現在，跑完的算到最後一次寫紀錄，不知道何時開始的是 0', () {
    expect(agentElapsed(agent(startedAt: 1000, updatedAt: 3000), 9000), 8000);
    expect(agentElapsed(agent(startedAt: 1000, updatedAt: 3000, state: 'done'), 9000), 2000);
    expect(agentElapsed(agent(startedAt: 1000, state: 'stopped'), 9000), 0);
    expect(agentElapsed(agent(), 9000), 0);
  });

  test('對不上紀錄時的狀態：背景跑的照這一輪算，其餘照工具結果與對話在不在跑', () {
    final launched = ResultEvent(id: 't1', ok: true, text: 'Async agent launched successfully.');
    expect(fallbackState(step(result: launched), live: false, round: RoundState.done), SubagentState.done);
    expect(fallbackState(step(result: launched), live: true, round: RoundState.ongoing), SubagentState.running);
    expect(fallbackState(step(result: launched), live: false, round: RoundState.stopped), SubagentState.stopped);
    final agyLaunched = ResultEvent(
      id: 't1',
      ok: true,
      text: 'Created the following subagent:\n{"conversationId":"2f75816b-60e1-4cf6-a5b1-7b4563610ef9"}',
    );
    expect(fallbackState(step(result: agyLaunched), live: true, round: RoundState.ongoing), SubagentState.running);
    expect(fallbackState(step(result: agyLaunched), live: false, round: RoundState.done), SubagentState.done);
    expect(
      fallbackState(
        step(
          result: ResultEvent(id: 't1', ok: true, text: '查完了'),
        ),
        live: true,
        round: RoundState.ongoing,
      ),
      SubagentState.done,
    );
    expect(
      fallbackState(
        step(result: ResultEvent(id: 't1', ok: false)),
        live: true,
        round: RoundState.ongoing,
      ),
      SubagentState.stopped,
    );
    expect(fallbackState(step(), live: true, round: RoundState.ongoing), SubagentState.running);
    expect(fallbackState(step(), live: false, round: RoundState.stopped), SubagentState.stopped);
  });

  group('DockSubagentsTracker 與活動摘要', () {
    Subagent make(String id, String state, {int? startedAt, int? updatedAt, String desc = '', bool bg = false}) =>
        Subagent.fromJson({
          'id': id,
          'agentType': 'Explore',
          'description': desc,
          'background': bg,
          'tools': 2,
          'state': state,
          'startedAt': ?startedAt,
          'updatedAt': ?updatedAt,
        });

    test('歷史已完成的子代理不列入；運行中轉完成後短暫保留再移除；接續後再次運行重新顯示', () {
      final tracker = DockSubagentsTracker(linger: const Duration(seconds: 15));
      // 初始就有一個歷史 done 與一個背景 running：只列 running。
      var visible = tracker.sync([
        make('old', 'done', startedAt: 1000, updatedAt: 2000),
        make('bg1', 'running', startedAt: 5000, updatedAt: 9000, bg: true),
      ], 10_000);
      expect(visible.map((a) => a.id), ['bg1']);
      expect(tracker.nextExpiry(10_000), isNull);

      // bg1 跑完：進入 15 秒保留視窗。
      visible = tracker.sync([
        make('old', 'done', startedAt: 1000, updatedAt: 2000),
        make('bg1', 'done', startedAt: 5000, updatedAt: 12_000, bg: true),
      ], 12_000);
      expect(visible.map((a) => a.id), ['bg1']);
      expect(visible.single.state, SubagentState.done);
      expect(tracker.nextExpiry(12_000), const Duration(seconds: 15));

      // 14.9 秒仍在；15 秒到期自動移除。
      expect(tracker.sync([make('bg1', 'done', startedAt: 5000, updatedAt: 12_000)], 26_900).map((a) => a.id), ['bg1']);
      expect(tracker.sync([make('bg1', 'done', startedAt: 5000, updatedAt: 12_000)], 27_000), isEmpty);
      expect(tracker.nextExpiry(27_000), isNull);

      // 經 SendMessage 接續後 bg1 再次變回 running：重新顯示並清掉先前的結束計時。
      visible = tracker.sync([make('bg1', 'running', startedAt: 5000, updatedAt: 30_000)], 31_000);
      expect(visible.map((a) => a.id), ['bg1']);
      expect(tracker.nextExpiry(31_000), isNull);

      // 這次中斷也短暫保留，reset 會全部清掉。
      visible = tracker.sync([make('bg1', 'stopped', startedAt: 5000, updatedAt: 32_000)], 32_000);
      expect(visible.single.state, SubagentState.stopped);
      tracker.reset();
      expect(tracker.visible, isEmpty);
    });

    test('subagentActivityOf 擷取正在運行的工具或思考標題，subagentDockSubtitle 正確組合狀態與用時', () {
      final activity = subagentActivityOf([
        {'kind': 'user', 'id': 'u1', 'at': 1000, 'text': '查程式碼'},
        {'kind': 'tool', 'id': 't1', 'at': 2000, 'name': 'Bash', 'summary': 'cargo test', 'description': '執行測試'},
      ]);
      expect(activity, '运行 執行測試');

      // 說明已以動詞「运行」開頭時不重複拼接（例如「运行队列测试」不變成「运行 运行队列测试」）。
      final dedup = subagentActivityOf([
        {'kind': 'user', 'id': 'u1', 'at': 1000, 'text': '跑測試'},
        {'kind': 'tool', 'id': 't1', 'at': 2000, 'name': 'Bash', 'summary': 'flutter test', 'description': '运行队列测试'},
      ]);
      expect(dedup, '运行队列测试');

      final thinking = subagentActivityOf([
        {'kind': 'user', 'id': 'u1', 'at': 1000, 'text': '分析'},
        {'kind': 'thinking', 'id': 'th1', 'at': 2000, 'title': '比對邊界條件', 'text': '...'},
      ]);
      expect(thinking, '思考 比對邊界條件');
      expect(subagentActivityOf(const []), isNull);

      final running = make('r1', 'running', startedAt: 1000, updatedAt: 5000, desc: '檢查權限');
      expect(subagentDockTitle(running), '檢查權限');
      expect(subagentDockSubtitle(running, activity: activity, now: 16_000), '运行 執行測試 · 15s');
      expect(subagentDockSubtitle(running, now: 16_000), '运行中 · 2 次工具 · 15s');
      final done = make('r1', 'done', startedAt: 1000, updatedAt: 13_000, desc: '');
      expect(subagentDockTitle(done), 'Explore');
      expect(subagentDockSubtitle(done, now: 20_000), '已完成 · 12s');
      final stopped = make('r1', 'stopped', startedAt: 1000, updatedAt: 1000);
      expect(subagentDockSubtitle(stopped, now: 20_000), '已中断');
    });
  });
}
