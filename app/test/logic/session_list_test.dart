// 搬自 web/src/sessionList.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/session_list.dart';

Session make(String id, [Json patch = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'p',
  'title': id,
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': 1,
  'status': 'exited',
  'exitCode': 0,
  ...patch,
});

/// 照網頁端測試的 `{ ...session, 欄位: 值 }`。
Session patch(Session session, Json changes) => Session.fromJson({...session.raw, ...changes});

List<String> ids(List<Session> list) => [for (final session in list) session.id];

void main() {
  group('visible sessions', () {
    test('lists each piece of work once and leaves hidden sessions out', () {
      final old = make('old', {'agentSessionId': 'c1', 'createdAt': 1});
      final resumed = make('resumed', {'agentSessionId': 'c1', 'createdAt': 2, 'replaces': 'old'});
      final shell = make('shell', {'agent': 'shell', 'createdAt': 3});
      final reopened = make('reopened', {'agent': 'shell', 'createdAt': 4, 'replaces': 'shell'});
      final hidden = make('hidden', {'createdAt': 5, 'hiddenAt': 9});
      final all = [old, resumed, shell, reopened, hidden];
      expect(ids(visibleSessions(all, null)), ['resumed', 'reopened']);
      // 正打開的、仍在執行的會話自己就是一列。
      expect(ids(visibleSessions(all, 'old')), ['old', 'resumed', 'reopened']);
      expect(
        ids(
          visibleSessions([
            ...all,
            make('live', {'status': 'running'}),
          ], null),
        ),
        ['resumed', 'reopened', 'live'],
      );
    });

    test('keeps the older runs of a hidden piece of work out of sight too', () {
      final old = make('old', {'agentSessionId': 'c1', 'createdAt': 1});
      final resumed = make('resumed', {'agentSessionId': 'c1', 'createdAt': 2, 'replaces': 'old', 'hiddenAt': 5});
      expect(visibleSessions([old, resumed], null), isEmpty);
      expect(ids(hiddenSessions([old, resumed])), ['resumed']);
    });

    test('drops a hidden session from the hidden list once its conversation is resumed', () {
      final hidden = make('hidden', {'agentSessionId': 'c1', 'createdAt': 1, 'hiddenAt': 5});
      final resumed = make('resumed', {
        'agentSessionId': 'c1',
        'createdAt': 2,
        'replaces': 'hidden',
        'status': 'running',
      });
      expect(ids(hiddenSessions([hidden])), ['hidden']);
      expect(hiddenSessions([hidden, resumed]), isEmpty);
      expect(ids(visibleSessions([hidden, resumed], null)), ['resumed']);
    });

    test('sorts the hidden list by when it was hidden', () {
      final list = [
        make('a', {'hiddenAt': 3}),
        make('b', {'hiddenAt': 7}),
        make('c'),
      ];
      expect(ids(hiddenSessions(list)), ['b', 'a']);
    });
  });

  group('lineage', () {
    test('deletes the older runs a row stands for, never a row of its own', () {
      final first = make('first', {'agentSessionId': 'c1', 'createdAt': 1});
      final second = make('second', {'agentSessionId': 'c1', 'createdAt': 2, 'replaces': 'first'});
      final third = make('third', {'agentSessionId': 'c2', 'createdAt': 3, 'replaces': 'second'});
      final other = make('other', {'agentSessionId': 'c3', 'createdAt': 4});
      final all = [first, second, third, other];
      expect(withLineage(all, null, ['third'])..sort(), ['first', 'second', 'third']);
      expect(withLineage(all, null, ['other']), ['other']);
      // 正打開的舊會話自己就是一列：刪新的那次時不一起刪。
      expect(withLineage(all, 'first', ['third'])..sort(), ['second', 'third']);
      final running = patch(first, {'status': 'running'});
      expect(withLineage([running, second, third], null, ['third'])..sort(), ['second', 'third']);
    });

    test('survives a replacement loop', () {
      final a = make('a', {'replaces': 'b', 'createdAt': 1});
      final b = make('b', {'replaces': 'a', 'createdAt': 2});
      expect(withLineage([a, b], null, ['a'])..sort(), ['a', 'b']);
    });
  });

  group('接替它的會話', () {
    test('重新連接、恢復之後跟著最新的那次', () {
      final first = make('first', {'createdAt': 1});
      final second = make('second', {'createdAt': 2, 'replaces': 'first'});
      final third = make('third', {'createdAt': 4, 'replaces': 'second'});
      // 同一個被接替兩次（例如兩台裝置同時按了恢復）：照最新的那次。
      final twin = make('twin', {'createdAt': 3, 'replaces': 'second'});
      final all = [first, second, third, twin];
      expect(latestOf(all, 'first')?.id, 'third');
      expect(latestOf(all, 'third')?.id, 'third');
      expect(latestOf(all, 'gone'), isNull);
    });

    test('接替的關係繞成一圈也停得下來', () {
      final a = make('a', {'replaces': 'b', 'createdAt': 1});
      final b = make('b', {'replaces': 'a', 'createdAt': 2});
      expect(['a', 'b'], contains(latestOf([a, b], 'a')?.id));
    });
  });

  group('这次重启停掉的会话', () {
    bool resumable(String agent) => agent == 'claude' || agent == 'codex';
    test('只列这次启动标成中断、还在会话栏里、接得回对话的', () {
      const boot = 5_000;
      final now = make('now', {'status': 'interrupted', 'interruptedAt': boot, 'createdAt': 1});
      final older = make('older', {'status': 'interrupted', 'interruptedAt': 1_000, 'createdAt': 2});
      final legacy = make('legacy', {'status': 'interrupted', 'createdAt': 3});
      final shell = make('shell', {'status': 'interrupted', 'interruptedAt': boot, 'agent': 'shell'});
      final hidden = make('hidden', {'status': 'interrupted', 'interruptedAt': boot, 'hiddenAt': 9});
      final codex = make('codex', {'status': 'interrupted', 'interruptedAt': boot, 'agent': 'codex'});
      // 已經恢復過的（被新的接替）不再列。
      final restored = make('restored', {'status': 'interrupted', 'interruptedAt': boot, 'createdAt': 4});
      final successor = make('successor', {'status': 'running', 'replaces': 'restored', 'createdAt': 6});
      final all = [now, older, legacy, shell, hidden, codex, restored, successor];
      expect(ids(interruptedByRestart(all, null, boot, resumable))..sort(), ['codex', 'now']);
      // 舊的後端沒有啟動時間：一個都不列。
      expect(interruptedByRestart(all, null, null, resumable), isEmpty);
    });
  });

  group('range selection', () {
    const order = ['a', 'b', 'c', 'd'];
    test('selects everything between the last row and this one, in either direction', () {
      expect(rangeBetween(order, 'b', 'd'), ['b', 'c', 'd']);
      expect(rangeBetween(order, 'd', 'a'), ['a', 'b', 'c', 'd']);
      expect(rangeBetween(order, 'c', 'c'), ['c']);
    });
    test('falls back to the clicked row', () {
      expect(rangeBetween(order, null, 'b'), ['b']);
      expect(rangeBetween(order, 'gone', 'b'), ['b']);
      expect(rangeBetween(order, 'a', 'gone'), ['gone']);
    });
  });

  group('批量操作分到各台', () {
    test('只有一台时照旧，失败就丢出错误', () async {
      final sent = <List<Object?>>[];
      final result = await batchByServer(['a', 'b'], (_) => null, (server, ids) async {
        sent.add([server, ids]);
        return BatchResult(done: ids, failed: const []);
      });
      expect(sent, [
        [
          null,
          ['a', 'b'],
        ],
      ]);
      expect(result.done, ['a', 'b']);
      await expectLater(
        batchByServer(['a'], (_) => 'mac', (_, _) => Future.error(const ApiError('无法连接', 0))),
        throwsA(isA<ApiError>().having((error) => error.message, 'message', contains('无法连接'))),
      );
    });

    test('各台的会话送到那台，一台失败时那台的都算没做成', () async {
      const owner = <String, String?>{'a': null, 'm1': 'mac', 'm2': 'mac', 'l1': 'linux'};
      final sent = <List<Object?>>[];
      final result = await batchByServer(['a', 'm1', 'l1', 'm2'], (id) => owner[id], (server, ids) async {
        sent.add([server, ids]);
        if (server == 'linux') throw const ApiError('无法连接服务器「linux」', 0);
        return BatchResult(done: ids, failed: const []);
      });
      expect(sent, [
        [
          null,
          ['a'],
        ],
        [
          'mac',
          ['m1', 'm2'],
        ],
        [
          'linux',
          ['l1'],
        ],
      ]);
      expect(result.done, ['a', 'm1', 'm2']);
      expect(result.failed, [(id: 'l1', error: '无法连接服务器「linux」')]);
    });
  });

  group('batch wording', () {
    test('asks before ending processes or deleting, and says how many', () {
      expect(batchConfirm(BatchAction.hide, 3, 0), isNull);
      expect(batchConfirm(BatchAction.pin, 3, 2), isNull);
      expect(batchConfirm(BatchAction.unhide, 3, 0), isNull);
      expect(batchConfirm(BatchAction.hide, 3, 1), (
        text: '隐藏 3 个会话？其中 1 个正在运行，会先结束 CLI 进程；可以在「已隐藏」里找回，也能从历史对话接着做。',
        action: '结束并隐藏',
      ));
      expect(batchConfirm(BatchAction.hide, 2, 2)?.text, matches(RegExp(r'^隐藏 2 个会话？会先结束它们的 CLI 进程')));
      expect(batchConfirm(BatchAction.terminate, 4, 2), (
        text: '结束 2 个正在运行的 CLI 进程？进程会立即终止，保留的输出仍可查看。',
        action: '结束进程',
      ));
      expect(batchConfirm(BatchAction.delete, 5, 0)?.action, '删除');
      expect(batchConfirm(BatchAction.delete, 5, 2), (
        text: '删除 5 个会话？其中 2 个正在运行，会先结束 CLI 进程；只移除 Tap-Code 的记录与输出回放，CLI 自己的对话记录不受影响，之后仍可从历史对话恢复。',
        action: '结束并删除',
      ));
    });

    test('summarises partial failures', () {
      expect(failureText(BatchAction.delete, const BatchResult(done: ['a'], failed: [])), '');
      expect(
        failureText(
          BatchAction.delete,
          const BatchResult(done: [], failed: [(id: 'a', error: '会话不存在'), (id: 'b', error: '会话不存在')]),
        ),
        '2 个没有删除：会话不存在',
      );
      expect(failureText(BatchAction.hide, const BatchResult(done: [], failed: [(id: 'a', error: '')])), '1 个没有隐藏');
    });
  });

  group('一句話都沒說的新會話', () {
    final base = Session.fromJson({
      'id': 's1',
      'projectId': 'p',
      'title': '',
      'agent': 'claude',
      'executable': 'claude',
      'args': ['--session-id', 'x'],
      'createdAt': 0,
      'status': 'running',
      'exitCode': null,
      'cli': {'state': 'idle', 'since': 0},
    });
    test('新開、沒有主題、CLI 空著：算空的', () {
      expect(blankSession(base), isTrue);
      expect(blankSession(patch(base, {'agent': 'codex', 'args': <String>[]})), isTrue);
    });
    test('說過話、取過名、恢復的、排隊中、CLI 在忙、在 worktree 裡、終端會話：都不算', () {
      expect(blankSession(patch(base, {'topic': '修好登录页'})), isFalse);
      expect(blankSession(patch(base, {'name': '草稿'})), isFalse);
      expect(
        blankSession(
          patch(base, {
            'args': ['--resume', 'abc'],
          }),
        ),
        isFalse,
      );
      expect(
        blankSession(
          patch(base, {
            'agent': 'codex',
            'args': ['resume', '--last'],
          }),
        ),
        isFalse,
      );
      expect(blankSession(patch(base, {'replaces': 'old'})), isFalse);
      expect(
        blankSession(
          patch(base, {
            'queue': [
              {'id': 'q', 'text': 'hi', 'at': 0},
            ],
          }),
        ),
        isFalse,
      );
      expect(
        blankSession(
          patch(base, {
            'cli': {'state': 'busy', 'since': 0},
          }),
        ),
        isFalse,
      );
      expect(blankSession(patch(base, {'agent': 'shell'})), isFalse);
    });
  });

  group('移除項目', () {
    test('counts the sessions you can see in the sidebar and under 已隐藏, not the old records', () {
      final sessions = [
        make('run', {'status': 'running', 'createdAt': 5}),
        make('ended', {'createdAt': 4}),
        // 被恢復取代的舊紀錄：會一起刪，但不算在說明裡。
        make('old', {'createdAt': 3}),
        make('new', {'createdAt': 6, 'replaces': 'old'}),
        make('hidden', {'createdAt': 2, 'hiddenAt': 9}),
        make('elsewhere', {'projectId': 'other', 'status': 'running'}),
      ];
      expect(projectSummary(sessions, null, 'p'), (total: 4, hidden: 1, running: 1));
      expect(projectSummary(sessions, null, 'none'), (total: 0, hidden: 0, running: 0));
    });

    test('says what goes away and what stays', () {
      expect(
        removeProjectText('web-app', (total: 4, hidden: 1, running: 1)),
        '移除项目「web-app」？它的 4 个会话（含已隐藏的 1 个）会从 Tap-Code 删除，其中 1 个正在运行，会先结束。硬盘上的文件（包括 worktree）和 CLI 自己的对话记录都不动，之后还能重新添加项目、从历史对话接着做。',
      );
      expect(
        removeProjectText('web-app', (total: 2, hidden: 0, running: 0)),
        '移除项目「web-app」？它的 2 个会话会从 Tap-Code 删除。硬盘上的文件（包括 worktree）和 CLI 自己的对话记录都不动，之后还能重新添加项目、从历史对话接着做。',
      );
      expect(
        removeProjectText('空的', (total: 0, hidden: 0, running: 0)),
        '移除项目「空的」？硬盘上的文件（包括 worktree）和 CLI 自己的对话记录都不动，之后还能重新添加。',
      );
    });
  });
}
