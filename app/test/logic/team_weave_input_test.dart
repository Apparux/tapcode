import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team_timeline.dart';
import 'package:tap_code/logic/team_weave.dart';
import 'package:tap_code/logic/team_weave_input.dart';

const _now = 1_798_000_000_000;
const _m = 60000;

TimelineSnapshot _snapshot() => TimelineSnapshot.fromJson({
  'schema': 1,
  'teamId': 't',
  'asOf': _now,
  'from': _now - 600 * _m,
  'to': _now,
  'members': [
    {'sessionId': 'lead', 'name': '统筹', 'role': 'leader', 'agent': 'claude'},
    {'sessionId': 'a', 'name': '界面设计', 'role': 'member', 'agent': 'claude', 'colorIndex': 2},
    {'sessionId': 'b', 'name': '后端开发', 'role': 'member', 'agent': 'codex', 'colorIndex': 5},
    {'sessionId': 'gone', 'name': '已离开的成员', 'role': 'member', 'agent': 'agy', 'left': true},
  ],
  'segments': [
    for (final (id, who, code, start, end, open, status) in [
      ('s1', 'a', 'T1', 200, 150, false, 'done'),
      ('s2', 'a', 'T1', 140, 120, false, 'done'),
      ('s3', 'b', 'T2', 60, null, true, 'running'),
      ('s4', 'gone', 'T3', 400, 380, false, 'done'),
      ('s5', 'lead', 'T4', 90, 80, false, 'done'),
    ])
      {
        'id': id,
        'sessionId': who,
        'taskId': 'id-$code',
        'taskCode': code,
        'title': '任务 $code',
        'start': _now - start * _m,
        if (end != null) 'end': _now - end * _m,
        'open': open,
        'taskStatus': status,
        if (code == 'T2') 'reworkOf': 'T1',
      },
  ],
  'links': [
    {'seq': 1, 'kind': 'dispatch', 'from': 'lead', 'to': 'a', 'at': _now - 200 * _m, 'taskCode': 'T1', 'text': ''},
    {'seq': 2, 'kind': 'report', 'from': 'a', 'to': 'lead', 'at': _now - 120 * _m, 'taskCode': 'T1', 'text': ''},
    {'seq': 3, 'kind': 'user', 'from': '', 'to': 'lead', 'at': _now - 210 * _m, 'text': '开始'},
  ],
  'verifies': [
    {'id': 'v1', 'name': '测试', 'status': 'passed', 'start': _now - 118 * _m, 'end': _now - 110 * _m},
    {'id': 'v2', 'name': '测试', 'status': 'failed', 'start': _now - 160 * _m, 'end': _now - 155 * _m},
  ],
  'marks': [
    {'kind': 'batchStarted', 'ref': 'B1', 'title': '', 'at': _now - 210 * _m},
    {'kind': 'batchMerged', 'ref': 'B1', 'title': '', 'at': _now - 105 * _m},
  ],
});

void main() {
  test('時間線的每一筆照原樣換成布的輸入，統籌不佔一束', () {
    final input = weaveInputOf(_snapshot(), now: _now);
    expect(input.members.map((m) => (m.id, m.colorIndex)), [('a', 2), ('b', 5), ('gone', null)]);
    expect(input.tasks.map((t) => (t.code, t.memberId, t.rounds.length, t.open, t.rework)), [
      ('T3', 'gone', 1, false, false),
      ('T1', 'a', 2, false, false),
      ('T2', 'b', 1, true, true),
    ]);
    expect(input.tasks.last.end, _now, reason: '進行中的織到現在');
    expect(input.dispatches.map((d) => (d.memberId, d.code)), [('a', 'T1')]);
    expect(input.merges.single.startedAt, _now - 210 * _m);
    expect(input.merges.single.title, 'B1');
    expect(input.passes, [_now - 110 * _m]);
    expect(input.failures.single.id, 'v2');
    expect(input.words, [_now - 210 * _m]);
  });

  test('已離開的成員用沒有染過的紗，仍排得進布裡', () {
    final layout = layoutWeave(weaveInputOf(_snapshot(), now: _now), const WeaveMetrics(width: 420));
    expect(layout.columns.map((m) => m.id), ['a', 'b', 'gone']);
    final dyes = WeaveDyes(dark: false, brand: 0x6D5BD0);
    expect(dyes.member.map((c) => c.packed), isNot(contains(dyes.memberYarn(null).packed)));
    expect(weaveCloth(layout, dyes).height, layout.rows);
  });
}
