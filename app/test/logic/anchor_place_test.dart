// 搬自 web/src/anchorPlace.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/anchor_place.dart';

// iPhone 17 Pro 主畫面 App：版面 812 高；鍵盤打開時看得到的只剩 415，iOS 把整頁捲了 397。
({double top, double bottom, double left}) chip(double top) => (top: top, bottom: top + 27, left: 46);

void main() {
  group('anchorPlace', () {
    test('鍵盤收著：在籌碼上方、左緣對齊', () {
      expect(
        anchorPlace(
          rect: chip(778),
          natural: 230,
          width: 250,
          visible: (top: 0, bottom: 812),
          shift: 0,
          clientWidth: 402,
        ),
        const AnchorPlace(left: 46, top: 778.0 - 6 - 230, height: 230, down: false),
      );
    });

    test('鍵盤開著、頁面捲了 397：照看得到的那一段算，換成固定定位的座標，貼在籌碼上方', () {
      // 量到的籌碼在看得到的那一段的 320（整頁的 717）。
      final place = anchorPlace(
        rect: chip(320),
        natural: 230,
        width: 250,
        visible: (top: 0, bottom: 415),
        shift: 397,
        clientWidth: 402,
      );
      expect(place.down, isFalse);
      expect(place.height, 230);
      // 下緣在籌碼上方 6px。
      expect(place.top + place.height, 320 + 397 - 6);
      // 整個在看得到的範圍裡。
      expect(place.top - 397, greaterThanOrEqualTo(8));
    });

    test('上方放不下：高度縮到上方剩下的，可以捲動；下方是鍵盤，不往下', () {
      final place = anchorPlace(
        rect: chip(320),
        natural: 375,
        width: 290,
        visible: (top: 0, bottom: 415),
        shift: 397,
        clientWidth: 402,
      );
      expect(place, const AnchorPlace(left: 46, top: 8.0 + 397, height: 320.0 - 6 - 8, down: false));
    });

    test('上方太窄、下方比較寬才往下', () {
      final place = anchorPlace(
        rect: chip(60),
        natural: 300,
        width: 250,
        visible: (top: 0, bottom: 812),
        shift: 0,
        clientWidth: 402,
      );
      expect(place, const AnchorPlace(left: 46, top: 60.0 + 27 + 6, height: 300, down: true));
    });

    test('可用範圍不足 120 時不蓋住狀態列或鍵盤', () {
      final place = anchorPlace(
        rect: chip(156),
        natural: 280,
        width: 250,
        visible: (top: 62, bottom: 217),
        shift: 0,
        clientWidth: 402,
      );
      expect(place, const AnchorPlace(left: 46, top: 70, height: 80, down: false));
    });

    test('按鈕因鍵盤移出畫面時，選單底緣仍留在可用範圍', () {
      final place = anchorPlace(
        rect: chip(340),
        natural: 260,
        width: 250,
        visible: (top: 62, bottom: 285),
        shift: 0,
        clientWidth: 402,
      );
      expect(place.top, 70);
      expect(place.top + place.height, 277);
    });

    test('靠右的籌碼：左緣往左移，不超出右邊', () {
      final place = anchorPlace(
        rect: (top: 778, bottom: 805, left: 300),
        natural: 200,
        width: 290,
        visible: (top: 0, bottom: 812),
        shift: 0,
        clientWidth: 402,
      );
      expect(place.left, 402 - 290 - 8);
    });
  });
}
