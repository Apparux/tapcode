// 搬自 web/src/dispatch.test.ts：同一批案例、同樣的預期值。
// 沒搬的一項：「starts a new conversation with the same settings」測的 freshArgs 要各 CLI 的適配器（見 lib/logic/dispatch.dart）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/dispatch.dart';
import 'package:tap_code/logic/format.dart';

Session make(String id, [Json patch = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'p',
  'title': id,
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': 1,
  'status': 'running',
  'exitCode': null,
  ...patch,
});

/// 照網頁端測試的 `{ ...session, 欄位: 值 }`。
Session patch(Session session, Json changes) => Session.fromJson({...session.raw, ...changes});

List<String> ids(List<Session> list) => [for (final session in list) session.id];

void main() {
  group('派工', () {
    test('finds the session it came from even after that one was resumed', () {
      final main = make('main', {'status': 'exited', 'createdAt': 1});
      final resumed = make('main2', {'replaces': 'main', 'createdAt': 5});
      final task = make('t1', {'origin': 'main', 'createdAt': 3});
      final sessions = [main, resumed, task];
      expect(originOf(sessions, task), 'main2');
      expect(originOf(sessions, resumed), isNull);
      expect(ids(dispatchedFrom(sessions, 'main2', 'main2')), ['t1']);
      // 被接替的舊紀錄、隱藏的不列；照派出的先後。
      final later = make('t2', {'origin': 'main2', 'createdAt': 9});
      final hidden = make('t3', {'origin': 'main2', 'createdAt': 8, 'hiddenAt': 10});
      expect(ids(dispatchedFrom([...sessions, later, hidden], 'main2', 'main2')), ['t1', 't2']);
    });

    test('names its worktree by the day and a short tail', () {
      final values = [0.1, 0.5, 0.9, 0.0];
      var at = 0;
      final name = dispatchWorktreeName(DateTime(2026, 10, 25).millisecondsSinceEpoch, () => values[at++]);
      expect(name, 'task-1025-3iw0');
      expect(name, matches(RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$')));
    });

    test('nests dispatched sessions right under the one that sent them', () {
      final main = make('main', {'createdAt': 1});
      final other = make('other', {'createdAt': 2});
      final t1 = make('t1', {'origin': 'main', 'createdAt': 3});
      final t2 = make('t2', {'origin': 'main', 'createdAt': 4});
      final deep = make('deep', {'origin': 't2', 'createdAt': 5});
      final stray = make('stray', {'origin': 'gone', 'createdAt': 6});
      // 會話欄裡新的在上。
      final list = [stray, deep, t2, t1, other, main];
      final (:order, :nested) = nestDispatched(list, list);
      expect(ids(order), ['stray', 'other', 'main', 't2', 'deep', 't1']);
      expect([...nested]..sort(), ['deep', 't1', 't2']);
      // 派它的會話不在這一串裡：照原位。
      expect(ids(nestDispatched([t1, other], [main, t1, other]).order), ['t1', 'other']);
      // 樹線從派它的那一列往下拉：只有直接接著派出去的會話、自己沒縮排的那一列算（再派出去的 t2 已經在線上）。
      expect([...treeParents(order, nested)], ['main']);
      expect(
        [
          ...treeParents([other, t1], {'t1'}),
        ],
        ['other'],
      );
      expect(treeParents([t1], {'t1'}), isEmpty);
    });

    test('keeps telling what a finished task said, even after you looked', () {
      const now = 100_000;
      // 剛開、那句話還排著：還在做，不是完成了。
      final fresh = make('t', {
        'cli': {'state': 'idle', 'since': 1},
        'queue': [
          {'id': 'q', 'text': '修好闪烁', 'at': 1, 'state': 'pending'},
        ],
      });
      expect(taskWorking(fresh), isTrue);
      // CLI 還沒取名：寫交給它的那句話。
      expect(taskTitle(patch(fresh, {'title': 'web-app · claude'})), '修好闪烁');
      expect(taskTitle(patch(fresh, {'topic': '首页闪烁'})), '首页闪烁');
      // Tap-Code 自動送的團隊通知排在前面時，仍寫使用者交給它的那句話。
      final noticed = make('t', {
        'title': 'web-app · claude',
        'cli': {'state': 'idle', 'since': 1},
        'queue': [
          {'id': 'n', 'text': '【Tap-Code 团队通知】进展', 'at': 1, 'state': 'pending', 'source': 'team', 'teamKind': 'notice'},
          {'id': 'q', 'text': '修好闪烁', 'at': 1, 'state': 'pending', 'source': 'user'},
        ],
      });
      expect(taskTitle(noticed), '修好闪烁');
      expect(taskStatus(fresh, now).text, isNot(contains('完成了')));
      final busy = make('t', {
        'cli': {
          'state': 'busy',
          'since': 1,
          'step': {'tool': 'Bash', 'text': 'npm test', 'open': true},
        },
      });
      expect(taskWorking(busy), isTrue);
      expect(taskStatus(busy, now).tone, RowTone.busy);
      expect(taskStatus(busy, now).text, contains('npm test'));
      // 做完了：看過了（seenAt 比做完晚）也照樣寫最後說的話。
      final done = make('t', {
        'cli': {
          'state': 'idle',
          'since': 50,
          'workedMs': 3000,
          'step': {'text': '修好了：动画重复触发'},
        },
        'seenAt': 90_000,
      });
      expect(taskWorking(done), isFalse);
      expect(taskStatus(done, now), (tone: RowTone.done, text: '完成了 · 修好了：动画重复触发'));
      // 還沒做過事（那句話沒送進去）：空閒，不說完成了。
      expect(
        taskStatus(
          make('t', {
            'cli': {'state': 'idle', 'since': 1},
          }),
          now,
        ),
        (tone: RowTone.idle, text: '空闲'),
      );
      expect(taskStatus(make('t', {'status': 'exited'}), now).text, '已结束');
    });
  });

  group('輸入卡上方那一塊的標題', () {
    test('只寫有的那一種，多種並存時用 · 接起來', () {
      expect(dockLabel(2, 0), '派出去的任务 2 个');
      expect(dockLabel(0, 1), '顺便问 1 个');
      expect(dockLabel(1, 2), '派出去的任务 1 个 · 顺便问 2 个');
      expect(dockLabel(0, 0, subagents: 3), '子代理 3 个');
      expect(dockLabel(2, 0, subagents: 1), '派出去的任务 2 个 · 子代理 1 个');
      expect(dockLabel(1, 2, subagents: 3), '派出去的任务 1 个 · 顺便问 2 个 · 子代理 3 个');
      expect(dockBusyLabel(busyTasks: 2), '2 个在做');
      expect(dockBusyLabel(runningSubagents: 2), '2 个在运行');
      expect(dockBusyLabel(busyTasks: 1, runningSubagents: 2), '1 个在做 · 2 个在运行');
      expect(dockBusyLabel(), '');
    });

    test('順便問的會話也掛在派它的會話底下', () {
      final main = make('main');
      final aside = make('aside', {'origin': 'main', 'aside': true, 'createdAt': 2});
      expect(ids(dispatchedFrom([main, aside], 'main', 'main')), ['aside']);
    });
  });
}
