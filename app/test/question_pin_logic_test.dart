// 停在頁頂的是哪一句、被推到哪裡（logic/question_pin.dart），不畫畫面。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/question_pin.dart';

typedef _Span = ({double top, double bottom});

PinSpot? _pin(
  List<int> turns,
  Map<int, _Span> shown, {
  Set<int> cards = const {},
  bool earlier = false,
  double gap = pinGap,
}) => questionPin(
  turns: turns,
  ask: (turn) => !cards.contains(turn),
  shown: shown,
  stick: 12,
  height: 40,
  gap: gap,
  earlier: earlier,
);

void main() {
  test('泡泡還沒整個捲過停留的位置時不停頂；捲過了就停在原處，底色從零開始變濃（那一句所在的一整行先濃）', () {
    // 停留的位置 12、一行 40：泡泡的下緣過了 52 才換。
    expect(_pin([0], {0: (top: 13, bottom: 53), 1: (top: 60, bottom: 900)}), isNull);
    expect(_pin([0], {0: (top: 12, bottom: 52), 1: (top: 60, bottom: 900)}), isNull);
    expect(_pin([0], {0: (top: 11, bottom: 51), 1: (top: 59, bottom: 900)}), (
      turn: 0,
      top: 12.0,
      cover: 1 / 16,
      hide: 1 / 4,
    ));
    expect(_pin([0], {0: (top: 4, bottom: 44), 1: (top: 52, bottom: 900)}), (
      turn: 0,
      top: 12.0,
      cover: 0.5,
      hide: 1.0,
    ));
    expect(_pin([0], {0: (top: -40, bottom: 0), 1: (top: 8, bottom: 900)}), (
      turn: 0,
      top: 12.0,
      cover: 1.0,
      hide: 1.0,
    ));
  });

  test('好幾行的泡泡等最後一行也到了才換，不會同時看到兩份', () {
    expect(_pin([0], {0: (top: -100, bottom: 60), 1: (top: 80, bottom: 900)}), isNull);
    expect(_pin([0], {0: (top: -110, bottom: 50), 1: (top: 70, bottom: 900)})?.turn, 0);
  });

  test('下一句接近時照它的上緣往上推，推走的速度跟內容一樣；推出頁面就沒有了，接著換成下一句', () {
    PinSpot? at(double next) =>
        _pin([0, 2], {1: (top: next - 800, bottom: next - 20), 2: (top: next, bottom: next + 40)});
    expect(at(200)!.top, 12);
    // 12 + 40 + 20 = 72：再近就開始推。
    expect(at(72)!.top, 12);
    expect(at(71)!.top, 11);
    expect(at(40)!.top, -20);
    expect(at(21)!.top, -39);
    expect(at(20), isNull);
    expect(at(13), isNull);
    expect(at(12), isNull);
    expect(at(11), (turn: 1, top: 12.0, cover: 1 / 16, hide: 1 / 4));
    // 每捲一個像素，那一句最多動一個像素，不會跳。
    double? before;
    for (var next = 200.0; next > 20; next -= 1) {
      final top = at(next)!.top;
      if (before != null) expect((before - top).abs(), lessThanOrEqualTo(1));
      before = top;
    }
  });

  test('這一輪的提問沒有建出來：建出來的最早一項之前的最後一輪就是它', () {
    final turns = [0, 10, 20, 30];
    expect(_pin(turns, {14: (top: -300, bottom: 200), 15: (top: 210, bottom: 900)})?.turn, 1);
    // 建出來的第一項就是某一輪的提問、還在畫面裡：前一輪停著，被它推。
    expect(_pin(turns, {20: (top: 65, bottom: 105), 21: (top: 120, bottom: 900)}), (
      turn: 1,
      top: 5.0,
      cover: 1.0,
      hide: 1.0,
    ));
    // 快取範圍裡、畫面上方的提問也算捲過了。
    expect(_pin(turns, {20: (top: -240, bottom: -200), 21: (top: -190, bottom: 900)})?.turn, 2);
  });

  test('斜線命令與整個換成卡片的通知：前一句不再停著，自己也不停', () {
    expect(_pin([0, 5], {6: (top: -10, bottom: 900)}, cards: {1}), isNull);
    expect(_pin([0, 5], {5: (top: 40, bottom: 80), 6: (top: 90, bottom: 900)}, cards: {1})?.turn, 0);
  });

  test('讀進來的第一輪之前還有內容：知道那一句問什麼才停', () {
    // 讀進來的從一輪的中間開始。
    final shown = {0: (top: -200.0, bottom: 300.0), 1: (top: 310.0, bottom: 350.0)};
    expect(_pin([1], shown), isNull);
    expect(_pin([1], shown, earlier: true), (turn: -1, top: 12.0, cover: 1.0, hide: 1.0));
    // 讀進來的第一項就是提問：前面那一輪的內容不在畫面上，不停。
    expect(_pin([0], {0: (top: 60, bottom: 100), 1: (top: 110, bottom: 900)}, earlier: true), isNull);
    // 還沒捲到讀進來的最上面以下時不停。
    expect(_pin([3], {0: (top: 46, bottom: 300)}, earlier: true), isNull);
  });

  test('什麼都沒建出來、沒有任何一輪時不停', () {
    expect(_pin([0, 2], {}), isNull);
    expect(_pin([], {0: (top: -100, bottom: 900)}), isNull);
  });

  test('頂端有浮著的按鈕、間隔較大時：跳到某一句停在 46，前一句已經整個推出去', () {
    expect(_pin([0, 2], {1: (top: -900, bottom: 20), 2: (top: 46, bottom: 86)}, gap: 46), isNull);
  });

  test('停著的那一行：換行與連續空白併成一個，很長的只取開頭', () {
    expect(pinText('  第一行\n\n第二行\t  結束 '), '第一行 第二行 結束');
    expect(pinText('長' * 5000).length, 400);
  });
}
