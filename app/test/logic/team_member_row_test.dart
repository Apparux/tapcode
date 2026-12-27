// 左側欄成員列（聊天清單樣式）的內容：第二行的先後、第一句的取法、哪些成員用兩行、統籌排在最前、成員顏色的編號。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/format.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_member_row.dart';

final _now = DateTime(2026, 6, 10, 15).millisecondsSinceEpoch;

TeamMember _member({
  String id = 's1',
  String role = 'member',
  String live = 'idle',
  Map<String, Object?>? activity,
  Map<String, Object?>? progress,
  Map<String, Object?>? latestReply,
  String? code,
  String? title,
  int approvals = 0,
  String? seat,
  bool archived = false,
  int? color,
}) => TeamMember.fromJson({
  'sessionId': id,
  'displayName': id,
  'role': role,
  'agent': 'claude',
  'liveState': live,
  'pendingApprovals': approvals,
  'activity': activity,
  'progress': ?progress,
  'latestReply': ?latestReply,
  'taskCode': ?code,
  'taskTitle': ?title,
  'leadershipSeat': ?seat,
  'leadershipSeatArchived': archived,
  'colorIndex': ?color,
});

Session _session({Map<String, Object?>? approval, Map<String, Object?>? cli, Map<String, Object?>? activity}) =>
    Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'agent': 'claude',
      'status': 'running',
      'createdAt': _now - 3600000,
      'activity': activity ?? {'lastOutputAt': _now - 1800000},
      'approval': ?approval,
      'cli': ?cli,
    });

void main() {
  test('第二行依序取：等你處理、正在執行、最新回覆、目前任務、最近會話', () {
    final progress = {'text': '已改好导航。接着跑测试。', 'at': _now - 60000};
    final activity = {'kind': 'command', 'text': '\n  flutter   test  \n第二行', 'at': _now - 120000};
    final session = _session();

    final full = _member(live: 'running', activity: activity, progress: progress, code: 'T1', title: '导航');
    expect(memberLine(full, session: session, now: _now), (
      kind: MemberLineKind.activity,
      text: 'flutter test',
      at: _now - 120000,
    ));
    final replied = _member(live: 'running', progress: progress, code: 'T1', title: '导航');
    expect(memberLine(replied, session: session, now: _now), (
      kind: MemberLineKind.reply,
      text: '已改好导航。',
      at: _now - 60000,
    ));
    final assigned = _member(live: 'running', code: 'T1', title: '导航');
    expect(memberLine(assigned, session: session, now: _now), (
      kind: MemberLineKind.task,
      text: 'T1 导航',
      at: _now - 1800000,
    ));
    expect(memberLine(_member(), session: session, now: _now), (
      kind: MemberLineKind.recent,
      text: '最近会话 14:30',
      at: _now - 1800000,
    ));
    expect(memberLine(_member(), now: _now), isNull, reason: '沒有任何紀錄時不寫');
  });

  test('最新回覆讀 latestReply，沒有時退回 progress；停下來之後照樣寫', () {
    final latest = {'text': '**已合入**导航改动。其余见说明。', 'at': _now - 90000};
    final progress = {'text': '旧的进度。', 'at': _now - 600000};
    final session = _session();

    final stopped = _member(latestReply: latest, progress: progress, code: 'T1', title: '导航');
    expect(memberLine(stopped, session: session, now: _now), (
      kind: MemberLineKind.reply,
      text: '已合入导航改动。',
      at: _now - 90000,
    ));
    expect(
      memberLine(
        _member(progress: progress),
        session: session,
        now: _now,
      )!.text,
      '旧的进度。',
    );

    // 回覆只有程式碼區塊、沒有可寫的句子時往下取，不拿更舊的 progress 充數。
    final code = _member(latestReply: {'text': '```sh\nflutter test\n```', 'at': _now}, progress: progress, code: 'T1');
    expect(memberLine(code, session: session, now: _now)!.text, 'T1');
  });

  test('latestReply 可為空，並納入相等與雜湊比較', () {
    final member = _member(latestReply: {'text': '已完成。', 'at': _now});
    expect(member.latestReply!.text, '已完成。');
    expect(member.latestReply!.at, _now);
    expect(_member().latestReply, isNull);

    final same = _member(latestReply: {'text': '已完成。', 'at': _now});
    expect(member, same);
    expect(member.hashCode, same.hashCode);
    expect(member, isNot(_member(latestReply: {'text': '已完成。', 'at': _now + 1})), reason: '時間不同也要重畫');
    expect(member, isNot(_member()));
  });

  test('等你處理的事由取自會話的審批；清單還沒有審批時只寫件數', () {
    final permission = _session(approval: {'id': 'a1', 'tool': 'Bash', 'summary': 'npm publish', 'at': _now - 30000});
    final asked = memberLine(
      _member(live: 'running'),
      session: permission,
      now: _now,
    )!;
    expect(asked.kind, MemberLineKind.waiting, reason: '會話先收到審批，不必等下一份摘要');
    expect(asked.text, '运行 npm publish');
    expect(asked.at, _now - 30000);

    final question = _session(
      approval: {
        'id': 'a2',
        'tool': 'AskUserQuestion',
        'summary': '',
        'questions': [
          {'question': '按钮放在哪一侧？', 'header': '按钮位置', 'options': <Object?>[]},
        ],
      },
    );
    expect(
      memberLine(
        _member(live: 'waiting_approval'),
        session: question,
        now: _now,
      )!.text,
      '按钮位置',
    );

    final trust = _session(cli: {'state': 'waiting', 'since': _now - 90000, 'prompt': 'trust'});
    final line = memberLine(
      _member(live: 'waiting_approval'),
      session: trust,
      now: _now,
    )!;
    expect(line.text, '确认信任这个文件夹');
    expect(line.at, _now - 90000);

    expect(memberLine(_member(live: 'waiting_approval', approvals: 2), now: _now)!.text, '2 项待批准');
    expect(waitingReason(_session()), isNull);
  });

  test('回覆的第一句略過程式碼區塊、表格與標題，並去掉 Markdown 記號', () {
    expect(firstReplySentence('## 结论\n\n**已完成** `app.dart` 的修改！下一步是测试。'), '已完成 app.dart 的修改！');
    expect(firstReplySentence('```dart\nfinal a = 1;\n```\n- 版本 v1.2.3 已发布'), '版本 v1.2.3 已发布');
    expect(firstReplySentence('````md\n```\n内层\n```\n````\n外层文字'), '外层文字');
    expect(firstReplySentence('| 文件 | 行数 |\n|---|---|\n| a.dart | 10 |\n\n共改动一个文件。'), '共改动一个文件。');
    expect(firstReplySentence('文件 | 行数\n--- | ---\na.dart | 10\n\n说明在后面'), '说明在后面');
    expect(firstReplySentence('Fixed it. All tests pass.'), 'Fixed it.');
    expect(firstReplySentence('Use e.g. the flag'), 'Use e.g. the flag');
    expect(firstReplySentence('## 只有标题'), '只有标题');
    expect(firstReplySentence('```\n只有代码\n```\n---\n'), '');
  });

  test('工作中、在等你、有未讀、目前開啟的成員用兩行，其餘一行', () {
    bool two(TeamMember member, {Session? session, bool active = false, bool unread = false}) =>
        memberUsesTwoLines(member, session: session, active: active, unread: unread);
    expect(two(_member(live: 'running')), isTrue);
    expect(two(_member(live: 'waiting_approval')), isTrue);
    expect(two(_member(), unread: true), isTrue);
    expect(two(_member(), active: true), isTrue);
    for (final live in ['idle', 'done', 'sleeping', 'standby', 'ended', 'blocked']) {
      expect(two(_member(live: live)), isFalse, reason: live);
    }
  });

  test('統籌排在最前，其餘維持原本的先後', () {
    final members = [
      _member(id: 'a'),
      _member(id: 'primary', role: 'leader', seat: 'primary'),
      _member(id: 'b'),
      _member(id: 'c'),
    ];
    expect([for (final member in leadersFirst(members)) member.sessionId], ['primary', 'a', 'b', 'c']);
  });

  test('成員顏色照摘要的編號；舊後端沒有編號時照名冊先後補，統籌席位沒有編號', () {
    TeamSummary team(List<TeamMember> members) => TeamSummary(
      id: 't',
      name: 't',
      projectId: 'p',
      autoWorktree: true,
      status: 'active',
      createdAt: 0,
      updatedAt: 0,
      members: members,
      stats: const TeamStats(),
    );
    final fresh = team([_member(id: 'lead', role: 'leader'), _member(id: 'a', color: 5), _member(id: 'b', color: 2)]);
    expect(
      [
        for (final id in ['lead', 'a', 'b', 'gone']) fresh.colorIndexOf(id),
      ],
      [null, 5, 2, null],
    );
    final old = team([
      _member(id: 'lead', role: 'leader'),
      _member(id: 'a'),
      _member(id: 'deputy', role: 'acting_leader', seat: 'deputy', archived: true),
      _member(id: 'b'),
    ]);
    expect(
      [
        for (final id in ['lead', 'a', 'deputy', 'b']) old.colorIndexOf(id),
      ],
      [null, 0, null, 1],
    );
    expect(_member(color: 3) == _member(color: 4), isFalse);
  });
}
