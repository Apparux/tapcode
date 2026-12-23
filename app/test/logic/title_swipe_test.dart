// 頂欄標題左右滑換會話的純邏輯（lib/logic/title_swipe.dart）：門檻照 web/src/TopbarNav.tsx 的 SwipeTitle，相鄰的會話照
// web/src/App.tsx 的 topbarNav.neighbours（會話欄看得到的列）。網頁端沒有這一段的 vitest，案例照它的程式寫。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/session_order.dart';
import 'package:tap_code/logic/title_swipe.dart';

import 'session_order_test.dart' show a1, a2, all, b1, hour, make, now, state;

void main() {
  group('判斷方向', () {
    test('兩個方向都還沒移出 10 時不判斷', () {
      expect(swipeIntent(0, 0), SwipeIntent.undecided);
      expect(swipeIntent(9.9, -9.9), SwipeIntent.undecided);
      expect(swipeIntent(-9, 5), SwipeIntent.undecided);
    });

    test('左右是上下的 1.5 倍以上才算左右滑', () {
      expect(swipeIntent(10, 0), SwipeIntent.horizontal);
      expect(swipeIntent(-12, 3), SwipeIntent.horizontal);
      expect(swipeIntent(15, 10), SwipeIntent.horizontal);
      expect(swipeIntent(-15, -10), SwipeIntent.horizontal);
    });

    test('以上下為主的不是在切換', () {
      expect(swipeIntent(0, 10), SwipeIntent.vertical);
      expect(swipeIntent(14.9, 10), SwipeIntent.vertical);
      expect(swipeIntent(-20, 40), SwipeIntent.vertical);
    });
  });

  group('標題的位移', () {
    test('那一邊有會話時跟著手指', () {
      expect(swipeShift(-80, target: true), -80);
      expect(swipeShift(120, target: true), 120);
    });

    test('那一邊沒有會話時越拉越緊', () {
      expect(swipeShift(60, target: false), 30);
      expect(swipeShift(-80, target: false), closeTo(-34.29, 0.01));
      expect(swipeShift(600, target: false), closeTo(54.55, 0.01));
    });

    test('從位移找回手指拉了多少（彈回的途中又按住）', () {
      for (final offset in [-150.0, -40.0, 0.0, 25.0, 90.0]) {
        expect(swipeOffset(swipeShift(offset, target: false), target: false), closeTo(offset, 1e-9));
        expect(swipeOffset(swipeShift(offset, target: true), target: true), offset);
      }
    });

    test('越拉越緊時手指的速度照斜率縮小', () {
      expect(swipeSlope(-80, target: true), 1);
      expect(swipeSlope(0, target: false), 1);
      // 拉了 60：位移 30，斜率 1/(1+1)² = 0.25。
      expect(swipeSlope(30, target: false), closeTo(0.25, 1e-9));
    });

    test('往左是下一個、往右是上一個', () {
      final neighbours = (prev: a1, next: b1);
      expect(swipeTarget(neighbours, -5), b1);
      expect(swipeTarget(neighbours, 5), a1);
      expect(swipeTarget((prev: a1, next: null), -5), isNull);
    });

    test('減少動態效果時只照距離淡出，最多淡到 0.4', () {
      expect(swipeFade(0), 1);
      expect(swipeFade(-80), closeTo(0.6, 1e-9));
      expect(swipeFade(40), closeTo(0.8, 1e-9));
      expect(swipeFade(300), closeTo(0.4, 1e-9));
    });
  });

  group('放手時切不切過去', () {
    // 手機 402 寬的標題：233.2（含左邊的 2），28% 是 65.3。
    const width = 233.2;

    test('移過標題寬度的 28% 就切過去', () {
      expect(swipeCommits(shift: -66, velocity: 0, width: width, target: true), isTrue);
      expect(swipeCommits(shift: 66, velocity: 0, width: width, target: true), isTrue);
      expect(swipeCommits(shift: -65, velocity: 0, width: width, target: true), isFalse);
    });

    test('往拉的方向一甩（超過 0.45 px/ms）且移過 28 也切過去', () {
      expect(swipeCommits(shift: -29, velocity: -0.5, width: width, target: true), isTrue);
      expect(swipeCommits(shift: 29, velocity: 0.5, width: width, target: true), isTrue);
      expect(swipeCommits(shift: -27, velocity: -2, width: width, target: true), isFalse);
      expect(swipeCommits(shift: -40, velocity: -0.45, width: width, target: true), isFalse);
    });

    test('往回甩的不切過去', () {
      expect(swipeCommits(shift: -50, velocity: 1.2, width: width, target: true), isFalse);
    });

    test('那一邊沒有會話時一律彈回', () {
      expect(swipeCommits(shift: -200, velocity: -3, width: width, target: false), isFalse);
    });
  });

  group('相鄰的會話', () {
    // 會話欄由上而下：置頂 p，資料夾 alpha 的 a2、a1（較早建立的在前），資料夾 beta 的 b1（old 已結束，收在「已结束」裡）。
    test('上一列與下一列；到頭了沒有', () {
      final order = navOrder(state(all, activeId: 'a2'));
      expect(neighboursOf(order, 'a2').prev?.id, 'p');
      expect(neighboursOf(order, 'a2').next?.id, 'a1');
      expect(neighboursOf(navOrder(state(all, activeId: 'p')), 'p').prev, isNull);
      expect(neighboursOf(navOrder(state(all, activeId: 'b1')), 'b1').next, isNull);
    });

    test('滑過去再滑回來，回到剛才那個', () {
      final next = neighboursOf(navOrder(state(all, activeId: 'a2')), 'a2').next!;
      expect(neighboursOf(navOrder(state(all, activeId: next.id)), next.id).prev?.id, 'a2');
    });

    test('跳過收起的資料夾與收著的「已结束」', () {
      final folded = navOrder(state(all, activeId: 'p', collapsed: ['a']));
      expect(neighboursOf(folded, 'p').next?.id, 'b1');
      final ended = navOrder(state(all, activeId: 'b1'));
      expect(neighboursOf(ended, 'b1').next, isNull);
      final open = navOrder(state(all, activeId: 'a1', endedOpen: ['a']));
      expect(neighboursOf(open, 'a1').next?.id, 'old');
    });

    test('正在看的會話在收起的資料夾裡：從它原本的位置往前後找', () {
      final folded = navOrder(state(all, activeId: 'a1', collapsed: ['a']));
      expect(neighboursOf(folded, 'a1').prev?.id, 'p');
      expect(neighboursOf(folded, 'a1').next?.id, 'b1');
    });

    test('只有一個會話時兩邊都沒有', () {
      final lone = make('lone', {'createdAt': now - hour});
      final order = navOrder(state([lone], activeId: 'lone'));
      expect(neighboursOf(order, 'lone'), (prev: null, next: null));
    });

    test('拿到的是會話本身（畫相鄰的標題要用）', () {
      final order = navOrder(state(all, activeId: 'a1'));
      expect(neighboursOf(order, 'a1').prev, same(a2));
      expect(neighboursOf(order, 'a1').next, same(b1));
    });
  });
}
