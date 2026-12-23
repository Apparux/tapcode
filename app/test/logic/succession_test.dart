// 新的執行接替舊的（lib/logic/succession.dart，照 web/src/App.tsx 的 successor 那一段）：正在看的換到最新的那一個、
// 恢復了又恢復就一路接到最新；重新連接換好了、正在看它時提示一次（這台按的馬上提示，後端自己做的等舊的標成換好）；
// 打開 App 之前就換好的不提示。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/succession.dart';

Session make(String id, [Json patch = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'p',
  'title': '',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  ...patch,
});

void main() {
  test('沒有接替的：不換、不提示', () {
    final step = Succession().follow([make('a'), make('b')], 'a');
    expect(step, (select: null, announce: false));
  });

  test('恢復（這台或別的裝置）：正在看的舊會話換到新的，不提示', () {
    final sessions = [
      make('old', {'status': 'exited'}),
      make('new', {'replaces': 'old', 'createdAt': 2}),
    ];
    final succession = Succession();
    expect(succession.follow(sessions, 'old'), (select: 'new', announce: false));
    // 已經在看新的、看別的、什麼都沒看：不換。
    expect(succession.follow(sessions, 'new'), (select: null, announce: false));
    expect(succession.follow([...sessions, make('other')], 'other'), (select: null, announce: false));
    expect(succession.follow(sessions, null), (select: null, announce: false));
  });

  test('恢復了又恢復：一路接到最新；同一個舊會話被接替兩次時照最晚開的', () {
    final sessions = [
      make('a', {'status': 'exited'}),
      make('b', {'status': 'exited', 'replaces': 'a', 'createdAt': 2}),
      make('b2', {'status': 'exited', 'replaces': 'a', 'createdAt': 3}),
      make('c', {'replaces': 'b2', 'createdAt': 4}),
    ];
    expect(Succession().follow(sessions, 'a').select, 'c');
    expect(Succession().follow(sessions, 'b').select, isNull);
    expect(Succession().follow(sessions, 'b2').select, 'c');
  });

  test('這台按的重新連接：換過去並提示一次', () {
    final succession = Succession()..reconnected.add('new');
    final sessions = [
      make('old', {
        'reconnect': {'config': 'c2'},
      }),
      make('new', {'replaces': 'old', 'createdAt': 2}),
    ];
    expect(succession.follow(sessions, 'old'), (select: 'new', announce: true));
    // 換過去之後清單又推來一次：不再提示。
    expect(succession.follow(sessions, 'new'), (select: null, announce: false));
  });

  test('後端自己做的（排定的、別台按的）：舊的正在重新連接時先換過去，標成換好了才提示', () {
    final succession = Succession();
    final running = [
      make('old', {
        'reconnect': {'config': 'c2', 'running': true},
      }),
      make('new', {'replaces': 'old', 'createdAt': 2}),
    ];
    expect(succession.follow(running, 'old'), (select: 'new', announce: false));
    final done = [
      make('old', {
        'status': 'exited',
        'reconnect': {'done': true},
      }),
      make('new', {'replaces': 'old', 'createdAt': 2}),
    ];
    expect(succession.follow(done, 'new'), (select: null, announce: true));
    expect(succession.follow(done, 'new'), (select: null, announce: false));
  });

  test('新的還沒撐過剛啟動（不是執行中）、或沒在看它們：不提示', () {
    final exited = [
      make('old', {
        'status': 'exited',
        'reconnect': {'done': true},
      }),
      make('new', {'replaces': 'old', 'createdAt': 2, 'status': 'exited'}),
    ];
    expect(Succession().follow(exited, 'old'), (select: 'new', announce: false));
    final elsewhere = [
      make('old', {
        'status': 'exited',
        'reconnect': {'done': true},
      }),
      make('new', {'replaces': 'old', 'createdAt': 2}),
      make('other'),
    ];
    final succession = Succession();
    // App 開著時才換好的（先看過換之前的清單）。
    succession.follow([make('old'), make('other')], 'other');
    expect(succession.follow(elsewhere, 'other'), (select: null, announce: false));
    // 之後才換到它：那時提示。
    expect(succession.follow(elsewhere, 'new'), (select: null, announce: true));
  });

  test('打開 App 之前就換好的（冷啟動、重新整理）：照樣換過去，不提示；之後才換好的照常提示', () {
    final before = [
      make('old', {
        'status': 'exited',
        'reconnect': {'done': true},
      }),
      make('new', {'replaces': 'old', 'createdAt': 2}),
    ];
    final succession = Succession();
    expect(succession.follow(before, 'old'), (select: 'new', announce: false));
    expect(succession.follow(before, 'new'), (select: null, announce: false));
    // 開著時又重新連接一次（後端自己做的）：換好時提示。
    final again = [
      ...before,
      make('newer', {'replaces': 'new', 'createdAt': 3}),
    ];
    again[1] = make('new', {
      'replaces': 'old',
      'createdAt': 2,
      'status': 'exited',
      'reconnect': {'done': true},
    });
    expect(succession.follow(again, 'new'), (select: 'newer', announce: true));
  });

  test('各台的清單還沒都到：先換過去但不提示、不記；都到了才把已經在的記成提示過', () {
    final before = [
      make('old', {
        'status': 'exited',
        'reconnect': {'done': true},
      }),
      make('new', {'replaces': 'old', 'createdAt': 2}),
    ];
    final succession = Succession();
    expect(succession.follow(before, 'new', settled: false), (select: null, announce: false));
    expect(succession.announced, isEmpty);
    expect(succession.follow(before, 'new'), (select: null, announce: false));
    expect(succession.announced, {'new'});
  });

  test('打開時舊的還在重新連接、或這台按的：不記成提示過，換好時照常提示', () {
    final running = [
      make('old', {
        'reconnect': {'config': 'c2', 'pending': true},
      }),
      make('new', {'replaces': 'old', 'createdAt': 2}),
    ];
    final succession = Succession();
    expect(succession.follow(running, 'old'), (select: 'new', announce: false));
    expect(succession.announced, isEmpty);
    final mine = Succession()..reconnected.add('new');
    final done = [
      make('old', {
        'status': 'exited',
        'reconnect': {'done': true},
      }),
      make('new', {'replaces': 'old', 'createdAt': 2}),
    ];
    expect(mine.follow(done, 'old'), (select: 'new', announce: true));
  });
}
