// 搬自 web/src/marquee.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/marquee.dart';

void main() {
  group('放不下的一行字左右滑', () {
    test('放得下不滑；多出來幾像素就往左滑幾像素，越長一輪越久，至少 6 秒', () {
      expect(marquee(0), isNull);
      expect(marquee(1.4), isNull);
      expect(marquee(12.2), (shift: -13, seconds: 6));
      expect(marquee(120), (shift: -120, seconds: 10));
    });

    test('那一格被擠得不到 2.5 個字寬時不滑，收成省略號；放得下、或那一格夠寬時照舊', () {
      // 手機的分支名稱 10.68px：「main」24 寬被擠成 17（「ıai」）。
      expect(squeezed(7, 17, 10.68), isTrue);
      // 放得下（差不到兩像素）：不管那一格多窄都照原樣。
      expect(squeezed(1.5, 17, 10.68), isFalse);
      // 長的名稱在 2.5 個字寬以上的那一格裡：照舊左右滑。
      expect(squeezed(150, 26.7, 10.68), isFalse);
      expect(squeezed(150, 26.6, 10.68), isTrue);
    });
  });
}
