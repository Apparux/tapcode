// 「团队动态」群聊排法（logic/team_chat.dart）：誰對誰說、哪些收進執行紀錄、合併、日期分隔、最下面的進行中與等你。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_chat.dart';
import 'package:tap_code/logic/team_pending.dart' show teamPendingItems;
import 'package:tap_code/logic/team_session.dart';

const _minute = 60 * 1000;
const _day = 24 * 60 * _minute;
const _base = 100 * _day + 10 * 60 * _minute;

DateTime _utc(int ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);

Map<String, Object?> _member(String id, String name, {int order = 1, String live = 'idle', String? task}) => {
  'sessionId': id,
  'displayName': name,
  'role': order == 0 ? 'leader' : 'member',
  'useWorktree': false,
  'sortOrder': order,
  'agent': 'claude',
  'status': 'running',
  'liveState': live,
  'taskId': ?task,
};

TeamSummary _team({String live = 'idle', String? task}) => TeamSummary.fromJson({
  'id': 'team',
  'name': '示例团队',
  'projectId': 'p',
  'status': 'active',
  'createdAt': 0,
  'updatedAt': 0,
  'members': [
    _member('lead', '统筹', order: 0),
    _member('a', '成员甲', live: live, task: task),
    _member('b', '成员乙', order: 2),
  ],
});

TeamEvent _event(int seq, int at, String kind, {Map<String, Object?> payload = const {}, String? sid, String? task}) =>
    TeamEvent.fromJson({
      'seq': seq,
      'teamId': 'team',
      'kind': kind,
      'sessionId': ?sid,
      'taskId': ?task,
      'createdAt': _base + at * _minute,
      'payload': payload,
    });

TeamEvent _dispatch(int seq, int at, String task, String to) => _event(
  seq,
  at,
  'dispatch',
  payload: {
    'text': '分派',
    'assignments': [
      {'code': task.toUpperCase(), 'title': '任务 $task', 'sessionId': to},
    ],
  },
  sid: 'lead',
  task: task,
);

TeamEvent _reply(int seq, int at, String text, String sid, [String? task]) =>
    _event(seq, at, 'reply', payload: {'text': text, 'key': 'k$seq'}, sid: sid, task: task);

List<TeamChatRow> _rows(
  List<TeamEvent> events, {
  TeamSummary? team,
  int now = _base + 60 * _minute,
  bool watchdog = false,
}) {
  final summary = team ?? _team();
  return teamChatRows(
    teamSessionLayout(events, const {}, summary, watchdogEnabled: watchdog),
    summary,
    now: now,
    pending: teamPendingItems(summary: summary, events: events, tasks: const {}, watchdogEnabled: watchdog, nowMs: now),
    localDay: _utc,
  );
}

void main() {
  test('派工、執行紀錄、回報：回覆與進度收成一列，回報是成員對統籌說的', () {
    final rows = _rows([
      _dispatch(1, 0, 't1', 'a'),
      _reply(2, 1, '开始处理', 'a', 't1'),
      _event(3, 2, 'task_progress', payload: {'text': '一半'}, sid: 'a', task: 't1'),
      _event(
        4,
        3,
        'approval',
        payload: {'approvalId': 'x', 'resolved': true, 'decision': 'allow'},
        sid: 'a',
        task: 't1',
      ),
      _event(5, 9, 'task_done', payload: {'text': '已完成'}, sid: 'a', task: 't1'),
    ]);
    expect(rows, hasLength(3));
    final dispatch = rows[0] as TeamChatMessageRow;
    expect(
      (dispatch.kind, dispatch.from.sessionId, dispatch.to.sessionId),
      (TeamChatMessageKind.dispatch, 'lead', 'a'),
    );
    expect((dispatch.taskCode, dispatch.taskTitle), ('T1', '任务 t1'));
    final steps = rows[1] as TeamChatProcessRow;
    expect([for (final step in steps.steps) step.event.seq], [2, 3, 4]);
    expect(steps.sessionIds, ['a']);
    final report = rows[2] as TeamChatMessageRow;
    expect((report.kind, report.from.sessionId, report.to.sessionId), (TeamChatMessageKind.report, 'a', 'lead'));
  });

  test('回報沒有改動檔案數時，用同一張卡片最後一則結論的', () {
    final rows = _rows([
      _dispatch(1, 0, 't1', 'a'),
      _event(
        2,
        1,
        'member_update',
        payload: {'text': '结论', 'autoProjected': true, 'filesChanged': 4, 'filesScope': 'turn'},
        sid: 'a',
        task: 't1',
      ),
      _event(3, 2, 'task_done', payload: {'text': '已完成'}, sid: 'a', task: 't1'),
    ]);
    expect((rows.last as TeamChatMessageRow).files, '本轮改动 4 个文件');
  });

  test('同一位對同一對象 5 分鐘內合併；換了對象、超過 5 分鐘、中間有系統事項時不合併', () {
    bool merged(TeamChatRow row) => (row as TeamChatMessageRow).merged;
    expect(_rows([_dispatch(1, 0, 't1', 'a'), _dispatch(2, 5, 't2', 'a')]).map(merged), [false, true]);
    expect(_rows([_dispatch(1, 0, 't1', 'a'), _dispatch(2, 6, 't2', 'a')]).map(merged), [false, false]);
    expect(_rows([_dispatch(1, 0, 't1', 'a'), _dispatch(2, 1, 't2', 'b')]).map(merged), [false, false]);
    final other = _rows([_dispatch(1, 0, 't1', 'a'), _dispatch(2, 1, 't2', 'b')]).last as TeamChatMessageRow;
    expect(other.sameSender, isTrue, reason: '同一位發出、對象不同：只省略頭像與名稱');
    final late = _rows([_dispatch(1, 0, 't1', 'a'), _dispatch(2, 6, 't2', 'b')]).last as TeamChatMessageRow;
    expect(late.sameSender, isFalse);
    final split = _rows([
      _dispatch(1, 0, 't1', 'a'),
      _event(2, 1, 'verify', payload: {'jobId': 'v', 'name': '完整测试', 'status': 'passed'}),
      _dispatch(3, 2, 't2', 'a'),
    ]);
    expect(merged(split.last), isFalse);
  });

  test('連續派工之間的執行紀錄放到這一串之後；隔太久、中間有回報時照原來的位置', () {
    List<String> keys(List<TeamEvent> events) => [for (final row in _rows(events)) row.key];
    final events = [_dispatch(1, 0, 't1', 'a'), _reply(2, 1, '收到', 'a', 't1')];
    expect(keys([...events, _dispatch(3, 2, 't2', 'b'), _reply(4, 3, '收到', 'b', 't2')]), [
      'msg:1',
      'msg:3',
      'steps:msg:1',
    ], reason: '鍵不變：正在看的執行紀錄不會因為再派一件而收起');
    expect(keys([...events, _dispatch(3, 7, 't2', 'b')]), ['msg:1', 'steps:msg:1', 'msg:3']);
    expect(
      keys([
        ...events,
        _event(3, 2, 'task_done', payload: {'text': '已完成'}, sid: 'a', task: 't1'),
      ]),
      ['msg:1', 'steps:msg:1', 'msg:3'],
    );
  });

  test('收起的摘要保留分行、去掉標記，略過空行與圍欄', () {
    expect(teamChatPeek('改两处：\n\n- **保存**失败没有恢复\n- 连续点击', 2), (text: '改两处：\n保存失败没有恢复', more: true));
    expect(teamChatPeek('```\nnpm test\n```', 1), (text: 'npm test', more: false));
  });

  test('任務完成或取消後，派工算已結束', () {
    TeamChatMessageRow first(List<TeamEvent> more) =>
        _rows([_dispatch(1, 0, 't1', 'a'), ...more]).first as TeamChatMessageRow;
    expect(first([]).settled, isFalse);
    expect(
      first([
        _event(2, 1, 'task_blocked', payload: {'text': '缺少接口'}, sid: 'a', task: 't1'),
      ]).settled,
      isFalse,
    );
    expect(
      first([
        _event(2, 1, 'task_done', payload: {'text': '已完成'}, sid: 'a', task: 't1'),
      ]).settled,
      isTrue,
    );
  });

  test('你直接發的訊息：這一輪的結論回給你；成員還在工作時先不當成回報', () {
    final events = [
      _event(1, 0, 'user_msg', payload: {'text': '先看登录页', 'targetSessionId': 'a'}, sid: 'a'),
      _reply(2, 1, '看完了', 'a'),
      _event(3, 1, 'member_update', payload: {'text': '看完了', 'autoProjected': true, 'replyKey': 'k2'}, sid: 'a'),
    ];
    final done = _rows(events);
    expect((done.first as TeamChatMessageRow).from, teamChatYou);
    final report = done.last as TeamChatMessageRow;
    expect((report.kind, report.event.seq, report.to), (TeamChatMessageKind.report, 2, teamChatYou));

    final working = _rows(events, team: _team(live: 'running'));
    expect(working[1], isA<TeamChatProcessRow>());
    expect((working.last as TeamChatWorkingRow).member.sessionId, 'a');
  });

  test('沒處理的審批放在最下面，排在進行中之後；等你處理的那一張不另外畫進行中', () {
    final team = TeamSummary.fromJson({
      'id': 'team',
      'name': '示例团队',
      'projectId': 'p',
      'status': 'active',
      'createdAt': 0,
      'updatedAt': 0,
      'members': [
        _member('lead', '统筹', order: 0),
        _member('a', '成员甲', live: 'waiting_approval', task: 't1'),
        _member('b', '成员乙', order: 2, live: 'running', task: 't2'),
      ],
    });
    final rows = _rows([
      _dispatch(1, 0, 't1', 'a'),
      _event(2, 1, 'approval', payload: {'approvalId': 'x', 'resolved': false}, sid: 'a', task: 't1'),
      _dispatch(3, 2, 't2', 'b'),
    ], team: team);
    expect(rows.map((row) => row.key), ['msg:1', 'msg:3', 'work:b', 'wait:approval:x']);
  });

  test('驗證、暫停、取消各自成一列；暫停是成員說的，不收進執行紀錄', () {
    final rows = _rows([
      _dispatch(1, 0, 't1', 'a'),
      _event(2, 1, 'task_blocked', payload: {'text': '缺少接口'}, sid: 'a', task: 't1'),
      _event(3, 2, 'verify', payload: {'jobId': 'v', 'name': '完整测试', 'status': 'failed'}),
      _event(4, 3, 'task_cancelled', payload: {'text': '任务已取消'}, sid: 'a', task: 't1'),
    ]);
    expect((rows[1] as TeamChatMessageRow).kind, TeamChatMessageKind.blocked);
    expect((rows[2] as TeamChatSystemRow).verifyFailed, isTrue);
    expect(rows[3], isA<TeamChatSystemRow>());
  });

  test('跨日插入分隔；全是今天的不放，第一則不是今天時也放', () {
    expect(_rows([_dispatch(1, 0, 't1', 'a')]).whereType<TeamChatDayRow>(), isEmpty);
    final rows = _rows([
      _dispatch(1, 0, 't1', 'a'),
      _dispatch(2, 24 * 60, 't2', 'a'),
    ], now: _base + _day + 60 * _minute);
    expect(rows.map((row) => row.runtimeType), [
      TeamChatDayRow,
      TeamChatMessageRow,
      TeamChatDayRow,
      TeamChatMessageRow,
    ]);
  });

  test('執行紀錄的鍵不隨後面新增的紀錄改變', () {
    final events = [_dispatch(1, 0, 't1', 'a'), _reply(2, 1, '一', 'a', 't1')];
    expect(_rows(events).last.key, _rows([...events, _reply(3, 2, '二', 'a', 't1')]).last.key);
  });

  test('只看一位成員：留下他發出與收到的、他的執行紀錄，空的日期分隔拿掉', () {
    final rows = _rows([
      _dispatch(1, -24 * 60, 't1', 'b'),
      _dispatch(2, 0, 't2', 'a'),
      _reply(3, 1, '甲的回复', 'a', 't2'),
      _reply(4, 2, '乙的回复', 'b', 't1'),
    ]);
    final only = filterTeamChatRows(rows, 'a');
    expect(only.whereType<TeamChatDayRow>(), hasLength(1));
    expect(only.whereType<TeamChatMessageRow>().single.event.seq, 2);
    expect(only.whereType<TeamChatProcessRow>().single.steps.single.event.seq, 3);
    expect(filterTeamChatRows(rows, null), same(rows));
  });

  test('概況：等你處理、異常、正在執行；失敗的驗證另放，後來通過的不算', () {
    TeamEvent verify(int seq, int at, String name, String status) =>
        _event(seq, at, 'verify', payload: {'jobId': 'v$seq', 'name': name, 'status': status});
    final glance = teamChatGlance(
      _rows([
        _dispatch(1, 0, 't1', 'a'),
        verify(2, 1, '相关测试', 'failed'),
        verify(3, 2, '相关测试', 'passed'),
        verify(4, 3, '完整测试', 'failed'),
        verify(5, 4, '完整测试', 'running'),
        _dispatch(6, 5, 't2', 'b'),
        _event(7, 6, 'task_blocked', payload: {'text': '缺少接口'}, sid: 'b', task: 't2'),
        _event(8, 7, 'approval', payload: {'approvalId': 'x', 'resolved': false}, sid: 'b', task: 't2'),
      ], team: _team(live: 'running', task: 't1')),
    );
    List<String> keys(List<TeamChatRow> rows) => [for (final row in rows) row.key];
    expect(keys(glance.waiting), ['wait:approval:x']);
    expect(keys(glance.failed), ['msg:7']);
    expect(keys(glance.noted), ['sys:4']);
    expect(keys(glance.working), ['work:a']);
    final none = teamChatGlance(_rows([_dispatch(1, 0, 't1', 'a')]));
    expect([...none.waiting, ...none.failed, ...none.working, ...none.noted], isEmpty);
  });

  test('只看概況列的一項：留下的正好是數到的那幾列，暫停的那一則補回是誰說的', () {
    final rows = _rows([
      _event(1, -24 * 60, 'verify', payload: {'jobId': 'v', 'name': '完整测试', 'status': 'interrupted'}),
      _dispatch(2, 0, 't1', 'a'),
      _event(3, 1, 'task_done', payload: {'text': '已完成'}, sid: 'a', task: 't1'),
      _event(4, 2, 'task_blocked', payload: {'text': '缺少接口'}, sid: 'a', task: 't2'),
    ]);
    expect((rows.last as TeamChatMessageRow).merged, isTrue);
    final glance = teamChatGlance(rows);
    final failed = focusTeamChatRows(rows, glance, TeamChatFocus.failed);
    expect(failed.whereType<TeamChatDayRow>(), hasLength(1));
    expect(failed.last.key, 'msg:4');
    expect(failed, hasLength(2));
    final noted = focusTeamChatRows(rows, glance, TeamChatFocus.noted);
    expect([noted.first is TeamChatDayRow, noted.last.key, noted.length], [true, 'sys:1', 2]);
    expect((failed.last as TeamChatMessageRow).merged, isFalse);
    expect(focusTeamChatRows(rows, glance, TeamChatFocus.waiting), isEmpty);
    expect(focusTeamChatRows(rows, glance, null), same(rows));
  });

  test('等你處理與異常加起來等於待處理清單的項數；驗證失敗與額度用完不算，也不計未讀', () {
    final team = TeamSummary.fromJson({
      'id': 'team',
      'name': '示例团队',
      'projectId': 'p',
      'status': 'active',
      'createdAt': 0,
      'updatedAt': 0,
      'watchdog': {'pendingLeaderNotices': 2, 'oldestPendingAt': _base, 'leaderBlockReason': 'offline'},
      'members': [
        _member('lead', '统筹', order: 0),
        _member('a', '成员甲', live: 'quota_exhausted', task: 't1'),
        _member('b', '成员乙', order: 2),
      ],
    });
    final events = [
      _dispatch(1, 0, 't1', 'a'),
      _dispatch(2, 0, 't2', 'b'),
      _event(3, 1, 'verify', payload: {'jobId': 'v', 'name': '完整测试', 'status': 'failed'}),
      _event(4, 2, 'task_blocked', payload: {'text': '缺少接口'}, sid: 'b', task: 't2'),
      _event(5, 3, 'approval', payload: {'approvalId': 'x', 'resolved': false}, sid: 'b', task: 't2'),
      // 沒寫任務的暫停（舊紀錄）。
      _event(6, 4, 'recovery', payload: {'text': '任务已暂停'}, sid: 'b'),
      _event(
        7,
        5,
        'team_watchdog',
        payload: {
          'incidentId': 'i7',
          'change': 'opened',
          'attention': {'id': 'i7', 'kind': 'noProgress', 'since': 1, 'taskId': 't1', 'sessionId': 'a'},
        },
        sid: 'a',
        task: 't1',
      ),
    ];
    final pending = teamPendingItems(
      summary: team,
      events: events,
      tasks: const {},
      watchdogEnabled: true,
      nowMs: _base,
    );
    final rows = _rows(events, team: team, watchdog: true);
    final glance = teamChatGlance(rows);
    expect(glance.waiting, hasLength(1));
    expect(glance.failed, hasLength(4));
    expect(glance.waiting.length + glance.failed.length, pending.length);
    expect([for (final row in glance.noted) row.key], ['sys:3', 'issue:quota:t1']);
    final unread = teamChatUnread(rows, seen: (at: _base + 30 * _minute, keys: {}), reading: false);
    expect(unread.count, 3, reason: '统筹无法接收通知、看守、审批');
  });

  test('暫停的任務在時間線上沒有暫停卡時，自成一項異常放在最下面', () {
    final events = [_dispatch(1, 1, 't1', 'a'), _reply(2, 2, '需要执行脚本。', 'a', 't1')];
    final summary = _team();
    final tasks = {
      't1': TeamTask.fromJson({
        'id': 't1',
        'code': 'T1',
        'title': '发布接口',
        'status': 'blocked',
        'assigneeSessionId': 'a',
        'updatedAt': _base + 3 * _minute,
      }),
    };
    final rows = teamChatRows(
      teamSessionLayout(events, tasks, summary, watchdogEnabled: false),
      summary,
      now: _base + 60 * _minute,
      pending: teamPendingItems(summary: summary, events: events, tasks: tasks),
      localDay: _utc,
    );
    final failed = teamChatGlance(rows).failed.single as TeamChatIssueRow;
    expect((rows.last.key, failed.key, failed.taskId), ('issue:paused:t1', 'issue:paused:t1', 't1'));
  });

  test('停止後重試、還在排隊：正在執行的是未完成的那一項，不是早已完成的上一項', () {
    final events = [_dispatch(1, 0, 't1', 'a'), _dispatch(2, 30, 't2', 'a')];
    final summary = _team(live: 'running', task: 't1');
    TeamChatWorkingRow working(String second) {
      final tasks = {
        for (final (id, status) in [('t1', 'done'), ('t2', second)])
          id: TeamTask.fromJson({'id': id, 'code': id.toUpperCase(), 'status': status, 'assigneeSessionId': 'a'}),
      };
      final rows = teamChatRows(
        teamSessionLayout(events, tasks, summary, watchdogEnabled: false),
        summary,
        now: _base + 60 * _minute,
        localDay: _utc,
      );
      return rows.whereType<TeamChatWorkingRow>().single;
    }

    expect((working('pending').card.taskId, working('pending').at), ('t2', _base + 30 * _minute));
    // 沒有未完成的任務時照執行內核給的。
    expect(working('done').card.taskId, 't1');
  });

  test('看守異常：有看守權限時算一項，解除後不算', () {
    TeamEvent watch(int seq, {required bool resolved}) => _event(
      seq,
      seq,
      'team_watchdog',
      payload: {
        'incidentId': 'i1',
        'text': '长时间没有进展',
        'change': resolved ? 'resolved' : 'raised',
        if (!resolved) 'attention': {'id': 'i1', 'kind': 'stalled', 'since': 1},
      },
      sid: 'a',
    );
    int failed(List<TeamEvent> events, {bool enabled = true}) =>
        teamChatGlance(_rows(events, watchdog: enabled)).failed.length;
    expect(failed([watch(1, resolved: false)]), 1);
    expect(failed([watch(1, resolved: false)], enabled: false), 0);
    expect(failed([watch(1, resolved: false), watch(2, resolved: true)]), 0);
  });

  test('同一項任務只算一次：會話結束的暫停併入看守，等你處理的不再另算看守異常', () {
    TeamEvent watch(int seq, String kind, String task, String sid, {String? approval}) => _event(
      seq,
      seq,
      'team_watchdog',
      payload: {
        'incidentId': 'i$seq',
        'change': 'opened',
        'attention': {
          'id': 'i$seq',
          'kind': kind,
          'since': 1,
          'taskId': task,
          'sessionId': sid,
          'actions': approval == null ? ['resend'] : ['viewApproval'],
          'approvalId': ?approval,
        },
      },
      sid: sid,
      task: task,
    );
    final rows = _rows([
      _dispatch(1, 0, 't1', 'a'),
      _dispatch(2, 0, 't2', 'b'),
      _event(3, 1, 'recovery', payload: {'text': '会话已结束，任务已暂停'}, sid: 'a', task: 't1'),
      watch(4, 'exited', 't1', 'a'),
      _event(
        5,
        3,
        'approval',
        payload: {
          'approvalId': 'x',
          'resolved': false,
          'questions': [
            {'question': '保留吗？', 'options': <Object>[]},
          ],
        },
        sid: 'b',
        task: 't2',
      ),
      watch(6, 'awaitingAnswer', 't2', 'b', approval: 'x'),
    ], watchdog: true);
    final glance = teamChatGlance(rows);
    expect([for (final row in glance.failed) row.key], ['issue:watchdog:i4']);
    expect([for (final row in glance.waiting) row.key], ['wait:approval:x']);
    expect(rows.whereType<TeamChatSystemRow>().single.paused, isNull, reason: '時間線上只寫發生過什麼');
    expect(rows.whereType<TeamChatProcessRow>().single.steps.single.event.seq, 6);
  });

  test('只看一位成員時，接在別人後面的派工補回派工的人', () {
    final rows = _rows([_dispatch(1, 0, 't1', 'a'), _dispatch(2, 1, 't2', 'b')]);
    expect((rows.last as TeamChatMessageRow).sameSender, isTrue);
    expect((filterTeamChatRows(rows, 'b').single as TeamChatMessageRow).sameSender, isFalse);
  });
}
