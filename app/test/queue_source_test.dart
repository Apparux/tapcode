// 佇列來源分類：QueuedMessage 照 `source`、`teamKind` 分出 Tap-Code 自動送的，舊的後端只照 `teamNotice` 分出團隊通知；
// 「排队」與自動訊息那一條的字（lib/logic/queue_source.dart）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/queue_source.dart';

QueuedMessage parse(Map<String, dynamic> extra) =>
    QueuedMessage.fromJson({'id': 'q', 'text': '好', 'at': 1, 'state': 'pending', ...extra});

void main() {
  test('新的後端：source 是 team 的是自動送的，teamKind 分通知與派工；user 或沒寫的是使用者打的', () {
    final notice = parse({'source': 'team', 'teamKind': 'notice'});
    expect((notice.automatic, notice.autoKind, notice.source, notice.teamKind), (true, 'notice', 'team', 'notice'));
    final task = parse({'source': 'team', 'teamKind': 'task'});
    expect((task.automatic, task.autoKind), (true, 'task'));
    final user = parse({'source': 'user'});
    expect((user.automatic, user.autoKind), (false, null));
    final plain = parse({});
    expect((plain.automatic, plain.autoKind, plain.source), (false, null, null));
    // 自動送的、後端沒寫種類：叫「团队消息」，不猜是哪一種。
    final unknown = parse({'source': 'team'});
    expect((unknown.automatic, unknown.autoKind, teamNoun(unknown)), (true, null, '团队消息'));
  });

  test('舊的後端：只有 teamNotice（沒有 source）的是團隊通知；派工分不出來，算使用者的', () {
    final notice = parse({
      'teamNotice': {'teamId': 't1', 'payload': <String, dynamic>{}},
    });
    expect((notice.automatic, notice.autoKind, notice.teamNotice), (true, 'notice', true));
    final task = parse({'text': '【Tap-Code 团队任务】T01 写测试'});
    expect(task.automatic, isFalse);
    expect(parse({'teamNotice': null}).automatic, isFalse);
  });

  test('「排队」只算使用者的；自動訊息那一條照種類寫條數', () {
    final queue = [
      parse({'id': 'a'}),
      parse({'id': 'b', 'source': 'team', 'teamKind': 'notice'}),
      parse({'id': 'c', 'source': 'user'}),
      parse({'id': 'd', 'source': 'team', 'teamKind': 'notice'}),
    ];
    expect([for (final item in userQueue(queue)) item.id], ['a', 'c']);
    expect([for (final item in teamQueue(queue)) item.id], ['b', 'd']);
    expect(teamPendingText(teamQueue(queue)), '团队通知待送达 2 条');
    expect(
      teamPendingText([
        parse({'source': 'team', 'teamKind': 'task'}),
      ]),
      '团队任务待送达 1 条',
    );
    final mixed = [
      ...teamQueue(queue),
      parse({'source': 'team', 'teamKind': 'task'}),
    ];
    expect(teamPendingText(mixed), '团队通知 2 条、团队任务 1 条待送达');
    expect(teamCounts(mixed), '团队通知 2 条、团队任务 1 条');
  });

  // 使用者的訊息附帶角色說明更新時，新的後端寫 source: user，同時帶 teamNotice（payload.withMessage 是 true）。
  test('有 source 時只看 source：使用者的訊息帶著 teamNotice 也是使用者的', () {
    final item = parse({
      'source': 'user',
      'teamNotice': {
        'teamId': 't1',
        'payload': {'withMessage': true},
      },
    });
    expect((item.automatic, item.autoKind), (false, null));
    final team = parse({
      'source': 'team',
      'teamKind': 'notice',
      'teamNotice': {
        'teamId': 't1',
        'payload': {'withMessage': false},
      },
    });
    expect((team.automatic, team.autoKind), (true, 'notice'));
  });

  test('沒有 source（舊的後端）：teamNotice 的 payload.withMessage 是 true 的附帶在使用者訊息上，不算自動訊息', () {
    final withMessage = parse({
      'teamNotice': {
        'teamId': 't1',
        'payload': {'withMessage': true},
      },
    });
    expect((withMessage.automatic, withMessage.teamNotice), (false, false));
    final alone = parse({
      'teamNotice': {
        'teamId': 't1',
        'payload': {'withMessage': false},
      },
    });
    expect((alone.automatic, alone.autoKind), (true, 'notice'));
  });

  group('發送失敗擋住了哪些', () {
    QueuedMessage item(String id, {String source = 'user', String? state, bool partial = false}) => parse({
      'id': id,
      'source': source,
      if (source == 'team') 'teamKind': 'notice',
      'state': ?state,
      'partial': partial,
    });
    List<String> ids(List<QueuedMessage> list) => [for (final item in list) item.id];

    test('新的後端：確定沒寫進 CLI 的自動訊息只擋後面的自動訊息，不擋使用者的', () {
      final failed = item('n1', source: 'team', state: 'failed');
      final queue = [item('u1'), item('n0', source: 'team'), failed, item('n2', source: 'team'), item('u2')];
      expect(ids(blockedBy(queue, failed)), ['n2']);
      expect(teamBlocker(queue), isNull);
      expect(blockedText(queue, failed), '处理之前，后面的团队通知 1 条暂不发送');
      expect(blockedText([item('u1'), failed], failed), isNull);
    });

    test('新的後端：可能已寫進一部分的自動訊息擋住全部，使用者的訊息也在等它', () {
      final failed = item('n1', source: 'team', state: 'failed', partial: true);
      final queue = [item('u1'), failed, item('n2', source: 'team'), item('u2', state: 'failed')];
      expect(ids(blockedBy(queue, failed)), ['u1', 'n2']);
      expect(teamBlocker(queue)?.id, 'n1');
      expect(blockedText(queue, failed), '处理之前，排队的 1 条消息与后面的团队通知 1 条暂不发送');
    });

    // 後端的 hard_failure 包含 group_started。
    test('新的後端：同一組已有一段寫進 CLI 的那一段失敗，擋住全部（使用者的訊息也等它）', () {
      final failed = parse({
        'id': 'n2',
        'source': 'team',
        'teamKind': 'notice',
        'state': 'failed',
        'group': 'g1',
        'groupStarted': true,
      });
      expect((failed.group, failed.groupStarted, failed.partial), ('g1', true, false));
      expect(hardFailure(failed), isTrue);
      final queue = [item('u1'), failed, item('n3', source: 'team')];
      expect(ids(blockedBy(queue, failed)), ['u1', 'n3']);
      expect(teamBlocker(queue)?.id, 'n2');
      expect(blockedText(queue, failed), '处理之前，排队的 1 条消息与后面的团队通知 1 条暂不发送');
      // 同一組還沒開始的（沒有 groupStarted）照一般的自動訊息：不擋使用者。
      final fresh = parse({'id': 'n4', 'source': 'team', 'teamKind': 'notice', 'state': 'failed', 'group': 'g2'});
      expect((fresh.groupStarted, hardFailure(fresh)), (false, false));
    });

    test('新的後端：失敗的使用者訊息照舊擋住全部', () {
      final failed = item('u1', state: 'failed');
      expect(ids(blockedBy([failed, item('u2'), item('n1', source: 'team')], failed)), ['u2', 'n1']);
    });

    test('舊的後端：只送最前面的一則，排在後面的全部停著', () {
      final failed = parse({
        'id': 'n1',
        'state': 'failed',
        'teamNotice': {'teamId': 't1', 'payload': <String, dynamic>{}},
      });
      final queue = [
        failed,
        parse({'id': 'u1'}),
        parse({'id': 'u2'}),
      ];
      expect(ids(blockedBy(queue, failed)), ['u1', 'u2']);
      expect(teamBlocker(queue)?.id, 'n1');
      expect(blockedText(queue, failed), '处理之前，排队的 2 条消息暂不发送');
      // 不在最前面的不擋使用者（前面的照樣先送）。
      expect(
        teamBlocker([
          parse({'id': 'u0'}),
          ...queue,
        ]),
        isNull,
      );
    });
  });

  // 看守通知（teamNotice.payload.watchdog）後端一律不重發；新舊後端都帶 teamNotice。
  test('看守通知：照 teamNotice.payload.watchdog 認出來，新舊後端都一樣', () {
    final fresh = parse({
      'source': 'team',
      'teamKind': 'notice',
      'teamNotice': {
        'teamId': 't1',
        'payload': {'watchdog': true},
      },
    });
    expect((fresh.automatic, fresh.watchdog), (true, true));
    final legacy = parse({
      'teamNotice': {
        'teamId': 't1',
        'payload': {'watchdog': true},
      },
    });
    expect((legacy.automatic, legacy.watchdog), (true, true));
    expect(parse({'source': 'team', 'teamKind': 'notice'}).watchdog, isFalse);
    expect(
      parse({
        'teamNotice': {'teamId': 't1', 'payload': <String, dynamic>{}},
      }).watchdog,
      isFalse,
    );
  });
}
