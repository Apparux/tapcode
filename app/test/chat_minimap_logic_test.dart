// 對話縮影的估算與排線（logic/chat_minimap.dart），不畫畫面。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_minimap.dart';
import 'package:tap_code/logic/transcript.dart';

const MiniMetrics _m = (width: 700, size: 14, px: 1);

MiniRow _row(String key, double height, {MiniKind kind = MiniKind.text, int turn = 0, int lines = 5}) =>
    MiniRow(key: key, shape: MiniShape(height, List.filled(lines, 0.5)), kind: kind, turn: turn);

/// 由舊到新 [turns] 輪，每輪一句 40 高的提問、一段 360 高的回覆；清單由新到舊。
ChatRows _rounds(int turns, {int unread = 0}) => ChatRows()
  ..update(
    [
      for (var i = turns - 1; i >= 0; i--) ...[
        _row('a$i', 360, turn: i),
        _row('u$i', 40, kind: MiniKind.ask, turn: i, lines: 1),
      ],
    ],
    width: 700,
    top: 0,
    bottom: 0,
    unread: unread,
  );

void main() {
  test('高度是內容的 15%，至少 36、最多頁高的 62%；不滿一頁不顯示', () {
    expect(minimapHeight(800, 800), 0);
    expect(minimapHeight(840, 800), 0);
    expect(minimapHeight(841, 800), closeTo(126.15, 0.001));
    expect(minimapHeight(180, 100), 36);
    expect(minimapHeight(2000, 800), closeTo(300, 0.001));
    expect(minimapHeight(1e6, 800), closeTo(496, 0.001));
  });

  test('一段字排成幾行、每行多長：全形字算一格，英文約半格', () {
    expect(miniLines('字' * 25, 10).lines, [1, 1, 0.5]);
    expect(miniLines('a' * 10, 10).lines.single, closeTo(0.52, 0.001));
    final paragraphs = miniLines('一二三\n\n四五', 10);
    expect(paragraphs.lines, [closeTo(0.3, 1e-9), closeTo(0.2, 1e-9)]);
    expect(paragraphs.gaps, 1);
    expect(miniLines('', 10).lines, isEmpty);
    // 程式碼的圍欄、表格的分隔列不是一行字。
    expect(miniLines('```dart\nfoo();\n```\n| a |\n|---|\n| b |', 20, markdown: true).lines, hasLength(3));
  });

  test('很長的字只看開頭、其餘照比例推算，行數與真的差不多', () {
    final long = List.generate(400, (i) => '第 $i 行的內容有這麼長').join('\n');
    final full = 400;
    expect(miniLines(long, 40).lines.length, closeTo(full, full * 0.1));
    expect(miniLines('字' * 1000000, 40).lines.length, lessThanOrEqualTo(600));
  });

  test('各種項目的估算：越長的回覆越高；你的話有字；收尾列不畫線', () {
    MiniShape of(Item item) => miniShape(item, _m);
    final short = of(AssistantItem(key: 'a', text: '好的。'));
    final long = of(AssistantItem(key: 'b', text: '一段很長的回覆。' * 100));
    expect(long.height, greaterThan(short.height * 5));
    // 50 個全形字寬：800 字是 16 行，一行 22.4 高。
    expect(long.lines, hasLength(16));
    expect(long.height, closeTo(16 * 22.4, 1));
    expect(of(UserItem(key: 'u', text: '')).lines, isNotEmpty);
    expect(of(TurnItem(key: 't', ms: 1000)).lines, isEmpty);
  });

  test('形狀照項目記著，換了欄寬才重算', () {
    final shapes = MiniShapes()..begin(_m);
    final item = AssistantItem(key: 'a', text: '字' * 200);
    final first = shapes.of(item);
    shapes.begin(_m);
    expect(identical(shapes.of(item), first), isTrue);
    shapes.begin((width: 350, size: 14, px: 1));
    expect(shapes.of(item).lines, hasLength(8));
  });

  test('量過的照量的；沒量過的照估的，並照量過的跟估的差多少校正', () {
    final rows = _rounds(10);
    expect(rows.before(20), 4000);
    // 量到的回覆都是估的 1.5 倍。
    for (var i = 0; i < 4; i += 2) {
      rows.measured(i, 540);
    }
    expect(rows.extent(0), 540);
    expect(rows.extent(1), 40);
    expect(rows.extent(10), 540);
    final version = rows.version;
    rows.measured(0, 540.2);
    expect(rows.version, version, reason: '差不到半個像素不算變了');
    // 換了寬度，量過的不算。
    rows.update(rows.rows, width: 600, top: 0, bottom: 0, unread: 0);
    expect(rows.extent(0), 360);
  });

  test('位置換算：某一項的某處與縮影上的高度互相換得回來', () {
    final map = _rounds(10, unread: 5).map();
    expect(map.total, 4000 + 5 * 400);
    expect(map.at('u0', 0), 2000);
    expect(map.at('a9', 1), 6000);
    for (final y in [2001.0, 2500.0, 3999.0, 5990.0]) {
      final spot = map.spot(y)!;
      expect(map.at(spot.key!, spot.share), closeTo(y, 0.001));
    }
    expect(map.spot(2020)!.key, 'u0');
    expect(map.turn(2020), 5);
    expect(map.turn(5999), 14);
    expect(map.turnTop(5), 2000);
    // 還沒讀進來的那一段：答得出是第幾輪，沒有項目可以跳。
    expect(map.spot(0), (key: null, share: 0.0, round: 0));
    expect(map.spot(1999)!.round, 4);
    expect(map.turnTop(3), 1200);
    expect(map.oldest, 'u0');
  });

  test('拖動時用的那一份不受之後的修正影響', () {
    final rows = _rounds(10);
    final held = rows.map();
    final before = held.at('u5', 0);
    rows.measured(18, 900);
    expect(rows.map().at('u5', 0), isNot(before));
    expect(held.at('u5', 0), before);
  });

  test('排線：由上到下、間隔足夠；你的話都在；等待處理的一定畫', () {
    final rows = _rounds(5);
    final marks = rows.map().marks(400);
    expect(marks.where((mark) => mark.kind == MiniKind.ask), hasLength(5));
    for (var i = 1; i < marks.length; i++) {
      expect(marks[i].y - marks[i - 1].y, greaterThanOrEqualTo(3 - 1e-9));
    }
    final waiting = ChatRows()
      ..update(
        [
          _row('waiting', 120, kind: MiniKind.wait, turn: 999, lines: 1),
          for (var i = 999; i >= 0; i--) ...[
            _row('a$i', 360, turn: i),
            _row('u$i', 40, kind: MiniKind.ask, turn: i, lines: 1),
          ],
        ],
        width: 700,
        top: 0,
        bottom: 0,
        unread: 0,
      );
    final dense = waiting.map().marks(500);
    expect(dense.last.kind, MiniKind.wait);
    // 上千輪：你的話抽著畫、至少隔 8，不會變成一整塊。
    final asks = [
      for (final mark in dense)
        if (mark.kind == MiniKind.ask) mark.y,
    ];
    expect(asks.length, inInclusiveRange(40, 63));
    for (var i = 1; i < asks.length; i++) {
      expect(asks[i] - asks[i - 1], greaterThanOrEqualTo(8 - 1e-9));
    }
    expect(dense.length, lessThanOrEqualTo(500 / 3 + 1));
  });
}
