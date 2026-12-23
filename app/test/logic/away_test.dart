// 離開期間的摘要（logic/away.dart）與這台裝置記下的「上次看到」（state/away_store.dart）：預期值照網頁端
// web/src/away.test.ts（認得常見的測試命令那一組在 turn_result_test.dart）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/away.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/state/away_store.dart';

ResultEvent _ok(String id, [bool pass = true]) => ResultEvent(uuid: id, id: id, ok: pass);

ToolStep _tool(String id, int at, String name, String summary, [ResultEvent? result]) =>
    ToolStep(key: id, id: id, at: at, name: name, summary: summary, result: result);

final _items = <Item>[
  UserItem(key: 'u0', at: 100, text: '旧的提问'),
  TurnItem(key: 't0', at: 150, ms: 50, cost: 9),
  UserItem(key: 'u1', at: 300, text: '修测试'),
  StepsItem(
    key: 's1',
    at: 310,
    steps: [
      _tool('a', 320, 'Edit', 'src/a.ts', _ok('a')),
      _tool('b', 330, 'Bash', 'npm test', _ok('b', false)),
      _tool('c', 340, 'Write', 'src/new.ts', _ok('c')),
      _tool('d', 350, 'Edit', 'src/a.ts', _ok('d')),
      _tool('e', 360, 'Bash', 'npx vitest run', _ok('e')),
    ],
  ),
  AssistantItem(key: 'r1', at: 370, text: '好了'),
  TurnItem(key: 't1', at: 380, ms: 80, cost: 0.4),
  UserItem(key: 'u2', at: 400, text: '再跑一次'),
  StepsItem(key: 's2', at: 410, steps: [_tool('f', 410, 'Bash', 'cargo test')]),
];

void main() {
  group('離開期間的摘要', () {
    test('只算離開之後的：輪數、改的檔案、最後一次測試、花費', () {
      final summary = awaySummary(_items, 200)!;
      expect(summary.turns, 1);
      expect(summary.first, 'u1');
      expect(summary.files, ['src/a.ts', 'src/new.ts']);
      expect(summary.tests, (ok: null, command: 'cargo test', runs: 3));
      expect(summary.cost, closeTo(0.4, 1e-9));
    });

    test('在一輪做到一半時離開：那一輪之後的步驟也算', () {
      final summary = awaySummary(_items, 335)!;
      expect(summary.turns, 1);
      expect(summary.files, ['src/new.ts', 'src/a.ts']);
      expect(summary.first, 'u2');
    });

    test('什麼都沒發生是 null', () {
      expect(awaySummary(_items, 500), isNull);
    });

    test('放到背景跑的測試：照之後到的結束通知寫結果，還沒到是還在跑', () {
      final running = ResultEvent(uuid: 'g', id: 'g', ok: true, text: 'Command running in background with ID: bg1');
      final items = <Item>[
        UserItem(key: 'u', at: 300, text: '在背景跑测试'),
        StepsItem(
          key: 's',
          at: 310,
          steps: [
            ToolStep(
              key: 'g',
              id: 'g',
              at: 320,
              name: 'Bash',
              summary: 'npm test',
              description: '跑测试',
              result: running,
            ),
          ],
        ),
        TurnItem(key: 't', at: 330, ms: 30, prompt: 'u'),
      ];
      expect(awaySummary(items, 200)!.tests?.ok, isNull);
      final ended = [
        ...items,
        UserItem(key: 'u2', at: 400, text: '别的事'),
        NoticeItem(key: 'n', at: 500, text: 'Background command "跑测试" failed with exit code 1', tool: 'g'),
      ];
      expect(awaySummary(ended, 200)!.tests?.ok, isFalse);
    });

    test('離開多久', () {
      expect(awayFor(25 * 60000), '25 分钟');
      expect(awayFor(130 * 60000), '2 小时 10 分');
      expect(awayFor(3 * 86400000), '3 天');
      expect(awayFor(10000), '1 分钟');
    });
  });

  group('每台裝置記下最後看到的時刻', () {
    test('記下、讀回', () {
      final store = AwayStore.memory();
      expect(store.lastSeen('s1'), isNull);
      store.markSeen('s1', 1234);
      expect(store.lastSeen('s1'), 1234);
    });

    test('只留最近的 120 個會話', () {
      final store = AwayStore.memory();
      for (var i = 0; i < 125; i++) {
        store.markSeen('s$i', 1000 + i);
      }
      expect(store.lastSeen('s0'), isNull);
      expect(store.lastSeen('s4'), isNull);
      expect(store.lastSeen('s5'), 1005);
      expect(store.lastSeen('s124'), 1124);
    });
  });
}
