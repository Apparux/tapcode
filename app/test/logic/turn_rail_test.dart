// 對話右側的跳轉點（logic/turn_rail.dart）：一輪一條刻度、讀到哪一輪、刻度跟清單一致；提問與中途插入的話。
// 預期值照網頁端 web/src/turnRail.test.ts。
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/turn_rail.dart';

void main() {
  pick();
  outline();

  test('刻度夠多時一條一輪，不夠時平均分配、第一條一定是第一輪', () {
    expect(buckets(3, 10), [0, 1, 2]);
    expect(buckets(10, 4), [0, 2, 5, 7]);
    expect(buckets(0, 4), isEmpty);
  });

  test('讀到的是最後一則頂端在閱讀線以上的提問；都在下面時是第一則', () {
    const tops = [0, 400, 1200, 2000];
    expect(readingAt(tops, 100), 0);
    expect(readingAt(tops, 400), 1);
    expect(readingAt(tops, 1999), 2);
    expect(readingAt(tops, 5000), 3);
    expect(readingAt(const [500, 900], 10), 0);
  });

  test('長對話只提供掛載項目的幾何，仍定位到正確輪次', () {
    final index = ReadingIndex(List.generate(10000, (i) => i * 3));
    expect(index.at({27000: -80, 27001: 0, 27002: 100, 27003: 300}, 96), 9000);
    expect(index.at({27001: -80, 27002: 0, 27003: 100}, 96), 9000);
    expect(index.at({27001: -80, 27002: 0, 27003: 96}, 96), 9001);
    expect(index.at({0: null, 27003: 80}, 96), 9001);
    expect(index.at({27003: null, 27004: 80}, 96), 9000);
    expect(index.at({}, 96), 0);
    expect(ReadingIndex([]).at({1: 0}, 96), 0);
  });

  test('虛擬化、選取保留與量不到幾何的組合維持原有閱讀判斷', () {
    final random = Random(350);
    final units = [for (var i = 0; i < 1000; i++) i * 3];
    final index = ReadingIndex(units);
    for (var trial = 0; trial < 200; trial++) {
      final shown = <int, double?>{
        for (var i = 0; i < 15; i++) random.nextInt(3000): random.nextBool() ? random.nextDouble() * 600 - 100 : null,
      };
      final first = shown.keys.reduce(min);
      var expected = 0;
      for (final (prompt, unit) in units.indexed) {
        final top = shown[unit];
        if (top != null ? top <= 96 : unit < first) expected = prompt;
      }
      expect(index.at(shown, 96), expected, reason: '第 $trial 組');
    }
  });

  test('刻度跟清單一致：列得出的是實線，再前面的是虛線', () {
    final ticks = buckets(40, 100);
    expect(tickAt(ticks, 18, 40, 19), (listed: false, target: 18));
    expect(tickAt(ticks, 19, 40, 19), (listed: true, target: 19));
    expect(tickAt(ticks, 39, 40, 19), (listed: true, target: 39));
    final many = buckets(1000, 100);
    expect(tickAt(many, 95, 1000, 955), (listed: true, target: 955));
    expect(tickAt(many, 94, 1000, 955), (listed: false, target: 940));
  });

  test('一則訊息一輪；工作中插入的掛在那一輪底下', () {
    final items = <Item>[
      UserItem(key: 'u1', uuid: 'u1', at: 1, text: '第一轮'),
      AssistantItem(key: 'a1', text: '好'),
      TurnItem(key: 't1', ms: 1),
      UserItem(key: 'u2', uuid: 'u2', at: 2, text: '第二轮'),
      StepsItem(
        key: 's2',
        steps: [ToolStep(key: 'x', id: 'x', name: 'Bash', summary: 'ls')],
      ),
      UserItem(key: 'u3', uuid: 'u3', at: 3, text: '顺便看一下这个'),
      AssistantItem(key: 'a2', text: '好'),
    ];
    final prompts = railPrompts(items);
    expect([for (final prompt in prompts) prompt.text], ['第一轮', '第二轮']);
    expect([for (final sub in prompts[1].inserts) sub.text], ['顺便看一下这个']);
    expect(sameRail(prompts, railPrompts(items)), isTrue);
    expect(railText('  很长\n\n的   一段  '), '很长 的 一段');
  });
}

void pick() {
  test('長按打開的清單放在哪裡：那一列對著手指，上下放得下幾列就放幾列，整個清單留在對話區裡', () {
    // 對話區 600 高；清單框 1、提示 33.7（chrome 35.7）；10 列、一列 37，內容 4 + 370 + 4。
    final place = placePanel(
      finger: 300,
      area: 600,
      offset: 1,
      chrome: 35.7,
      content: 378,
      center: 4 + 5 * 37 + 18.5,
      row: 37,
    );
    // 第 6 列（index 5）對著手指；內容放得下，不捲。
    expect(place.scroll, 0);
    expect(place.top + 1 + 4 + 5 * 37 + 18.5, closeTo(300, 0.01));
    // 手指太靠近上緣：清單貼著上緣（留 8），捲動清單本身讓那一列對著手指。
    final top = placePanel(
      finger: 30,
      area: 600,
      offset: 1,
      chrome: 35.7,
      content: 378,
      center: 4 + 9 * 37 + 18.5,
      row: 37,
    );
    expect(top.top, 8);
    expect(top.scroll, greaterThan(0));
  });

  test('手指在捲動區上下緣附近：越靠外捲得越快，在中間不捲', () {
    expect(edgeSpeed(300, 100, 500), 0);
    expect(edgeSpeed(100, 100, 500), -10);
    expect(edgeSpeed(500, 100, 500), 10);
    expect(edgeSpeed(40, 100, 500), -26);
  });

  test('一輪的詳情：最後的回答、用了幾次工具、收尾列的數字；最後一輪還在做是進行中', () {
    final items = <Item>[
      UserItem(key: 'u1', uuid: 'u1', at: 1, text: '第一轮'),
      StepsItem(
        key: 's1',
        steps: [ToolStep(key: 'x', id: 'x', name: 'Bash', summary: 'ls')],
      ),
      AssistantItem(key: 'a1', text: '**结果**：通过\n\n```\ncode\n```'),
      TurnItem(key: 't1', ms: 2000, cost: 0.5, added: 3, removed: 1),
      UserItem(key: 'u2', uuid: 'u2', at: 2, text: '第二轮'),
    ];
    final first = railDetail(items, 'u1', live: true)!;
    expect(
      [first.reply, first.ms, first.cost, first.added, first.removed, first.tools, first.live],
      ['结果：通过', 2000, 0.5, 3, 1, 1, false],
    );
    expect(railDetail(items, 'u2', live: true)!.live, isTrue);
    expect(railDetail(items, 'nope', live: false), isNull);
    expect(plainText('# 标题\n- [链接](https://a.b) ![图](x.png) | a | b |'), '标题 链接 a b');
  });
}

/// 大綱（web/src/useTranscript.test.ts 與 turnRail.test.ts 的 withOutline）。
void outline() {
  group('跳轉點的大綱', () {
    const held = (
      id: 'c1',
      before: 1000,
      limit: 3,
      prompts: [
        (offset: 100, at: null, text: '第一轮'),
        (offset: 400, at: null, text: '第二轮'),
        (offset: 800, at: null, text: '第三轮'),
      ],
    );

    test('對話往前讀、起點往前移時照樣能用，只給起點之前的', () {
      expect(usableOutline(held, 'c1', 1000), held.prompts);
      expect(outlineEnough(held, 'c1', 1000, 3), isTrue);
      // 往前讀進了第三輪：它已經在對話裡了。
      expect(usableOutline(held, 'c1', 600), held.prompts.sublist(0, 2));
      expect(outlineEnough(held, 'c1', 600, 3), isTrue);
    });

    test('換了對話、整份重讀後起點跑到它列到的位置後面：不能用，要再讀', () {
      expect(usableOutline(held, 'c2', 1000), isNull);
      expect(outlineEnough(held, 'c2', 1000, 3), isFalse);
      expect(usableOutline(held, 'c1', 1200), isNull);
      expect(outlineEnough(held, 'c1', 1200, 3), isFalse);
      expect(usableOutline(null, 'c1', 1000), isNull);
      expect(usableOutline(held, 'c1', null), isNull);
    });

    test('要更多輪時再讀；已經列到第一輪了（給的比要的少）就不必', () {
      expect(outlineEnough(held, 'c1', 1000, 5), isFalse);
      expect(outlineEnough((id: 'c1', before: 1000, limit: 20, prompts: held.prompts), 'c1', 1000, 40), isTrue);
    });

    test('清單前面接上大綱裡還沒讀進來的那幾輪：緊接在讀進來的前面、最多前面那麼多輪，點了要先讀進來', () {
      final loaded = [RailPrompt(key: 'u5', text: '第五轮')];
      final outline = [
        for (final round in [1, 2, 3, 4]) (offset: round * 100, at: round, text: '第$round轮'),
      ];
      // 前面還有 4 輪、大綱都寫得出：清單從第一輪開始。
      final rows = withOutline(loaded, outline, 4);
      expect(
        [for (final row in rows) (row.key, row.text, row.at, row.pending)],
        [
          ('outline:100', '第1轮', 1, true),
          ('outline:200', '第2轮', 2, true),
          ('outline:300', '第3轮', 3, true),
          ('outline:400', '第4轮', 4, true),
          ('u5', '第五轮', null, false),
        ],
      );
      // 前面只剩 2 輪沒讀進來（大綱是讀進更早的一段之前拿的）：只接最後兩輪。
      expect([for (final row in withOutline(loaded, outline, 2)) row.text], ['第3轮', '第4轮', '第五轮']);
      // 前面有 30 輪、大綱只列了 4 輪：清單從第 27 輪開始（再往前的捲到頂端再列）。
      expect(withOutline(loaded, outline, 30), hasLength(5));
      // 都讀進來了、還沒有大綱：照讀進來的那一份。
      expect(identical(withOutline(loaded, outline, 0), loaded), isTrue);
      expect(identical(withOutline(loaded, null, 4), loaded), isTrue);
      expect(identical(withOutline(loaded, const [], 4), loaded), isTrue);
    });

    test('後端給的一輪（offset、at、text）', () {
      expect(outlinePromptFromJson({'offset': 12, 'at': 3000, 'text': '问'}), (offset: 12, at: 3000, text: '问'));
      expect(outlinePromptFromJson({'offset': 5}), (offset: 5, at: null, text: ''));
    });
  });
}
