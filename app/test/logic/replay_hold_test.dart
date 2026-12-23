// 搬自 web/src/replayHold.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/replay_hold.dart';

void main() {
  group('回放等 PTY 的大小到了才交出去', () {
    test('還沒接上時不攢；接上之後攢著，大小到了照收到的順序交出去，之後不再攢', () {
      final hold = ReplayHold<String>();
      expect(hold.hold(1, 'a'), isFalse);
      hold.start();
      expect(hold.holding, isTrue);
      expect(hold.hold(2, 'b'), isTrue);
      expect(hold.hold(3, 'c'), isTrue);
      final out = <String>[];
      hold.release(out.add);
      expect(out, ['b', 'c']);
      expect(hold.holding, isFalse);
      expect(hold.hold(4, 'd'), isFalse);
      // 再交一次（例如大小之後又收到 control）：沒有東西。
      hold.release(out.add);
      expect(out, ['b', 'c']);
    });

    test('補齊的那一份已經有的不再交出去', () {
      final hold = ReplayHold<String>()..start();
      hold.hold(5, 'e');
      hold.hold(6, 'f');
      hold.hold(7, 'g');
      hold.drop(6);
      final out = <String>[];
      hold.release(out.add);
      expect(out, ['g']);
      // 不在攢時什麼都不做。
      hold.drop(10);
      expect(hold.holding, isFalse);
    });

    test('回放裡記著的改大小照收到的順序夾在輸出之間交出去；沒給改大小的就略過（照以前的做法）', () {
      final hold = ReplayHold<String>();
      // 不在攢時不收（呼叫的一方照順序改）。
      expect(hold.resize(0, 80, 24), isFalse);
      hold.start();
      expect(hold.sized, isFalse);
      hold.hold(1, 'a');
      expect(hold.sized, isFalse);
      hold.start();
      expect(hold.resize(0, 80, 24), isTrue);
      expect(hold.sized, isTrue);
      hold.hold(1, 'a');
      hold.hold(2, 'b');
      hold.resize(2, 120, 40);
      hold.hold(3, 'c');
      hold.resize(3, 60, 20);
      final out = <String>[];
      hold.release(out.add, (cols, rows) => out.add('$cols×$rows'));
      expect(out, ['80×24', 'a', 'b', '120×40', 'c', '60×20']);
      expect(hold.holding, isFalse);
      expect(hold.sized, isFalse);
      // 沒給改大小的（附屬終端的面板照容器的大小排）：只交輸出。
      hold.start();
      hold.resize(0, 80, 24);
      hold.hold(1, 'a');
      final plain = <String>[];
      hold.release(plain.add);
      expect(plain, ['a']);
    });

    test('補齊的那一份已經有的輸出與改大小不再交出去，記在它那一框之後的改大小留著', () {
      final hold = ReplayHold<String>()..start();
      hold.resize(4, 80, 24);
      hold.hold(5, 'e');
      hold.resize(5, 100, 30);
      hold.hold(6, 'f');
      hold.resize(6, 120, 40);
      hold.hold(7, 'g');
      hold.drop(6);
      final out = <String>[];
      hold.release(out.add, (cols, rows) => out.add('$cols×$rows'));
      expect(out, ['120×40', 'g']);
    });

    test('斷在大小之前：丟掉攢著的，傳回第一框的序號（游標退回它前面）；沒有攢著的是 null', () {
      final hold = ReplayHold<String>();
      expect(hold.clear(), isNull);
      hold.start();
      expect(hold.clear(), isNull);
      hold.start();
      // 第一則是回放開頭的大小：第一框照樣是 9。
      hold.resize(8, 80, 24);
      hold.hold(9, 'i');
      hold.hold(10, 'j');
      expect(hold.clear(), 9);
      expect(hold.holding, isFalse);
      final out = <String>[];
      hold.release(out.add);
      expect(out, isEmpty);
    });
  });
}
