// 搬自 web/src/menuPlace.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/menu_place.dart';

void main() {
  const view = (width: 400.0, height: 800.0);
  const screen = (left: 0.0, right: 400.0);

  group('placeMenu', () {
    test('右边、下面都放得下：左上角贴着指标', () {
      expect(
        placeMenu(x: 10, y: 100, width: 200, height: 300, area: screen, view: view),
        const MenuPlace(left: 10, top: 100),
      );
    });

    test('右边放不下：下拉选单贴着画面右缘（宽度变了右缘不动）', () {
      expect(
        placeMenu(x: 300, y: 100, width: 220, height: 300, dropdown: true, area: screen, view: view),
        const MenuPlace(right: 8, top: 100),
      );
    });

    test('右边放不下：右键选单翻到指标左边，右缘贴着指标', () {
      expect(
        placeMenu(x: 300, y: 100, width: 220, height: 300, area: screen, view: view),
        const MenuPlace(right: 100, top: 100),
      );
    });

    test('左右都放不下：贴着画面右缘', () {
      expect(
        placeMenu(x: 200, y: 100, width: 300, height: 300, area: screen, view: view),
        const MenuPlace(right: 8, top: 100),
      );
    });

    test('下面放不下：翻到上面，底边贴着按钮的上缘（高度变了底边不动）', () {
      expect(
        placeMenu(x: 10, y: 700, width: 200, height: 300, flipY: 680, area: screen, view: view),
        const MenuPlace(left: 10, bottom: 120),
      );
    });

    test('上下都放不下：贴着画面顶端', () {
      expect(
        placeMenu(x: 10, y: 500, width: 200, height: 700, area: screen, view: view),
        const MenuPlace(left: 10, top: 8),
      );
    });

    test('从抽屉打开：左右不超出抽屉', () {
      expect(
        placeMenu(x: 200, y: 100, width: 220, height: 300, dropdown: true, area: (left: 0, right: 340), view: view),
        const MenuPlace(right: 68, top: 100),
      );
    });

    test('键盘打开（iPhone）：只剩键盘上面那一段，放不下就翻到上面；固定定位照整页算，加上卷动的量', () {
      // 可视范围 0～416（键盘上面），页面卷了 396：量到的 y 是 351，固定定位要写 351 + 396。
      expect(
        placeMenu(
          x: 20,
          y: 351,
          width: 220,
          height: 95,
          flipY: 321,
          dropdown: true,
          area: screen,
          view: (width: 400, height: 812),
          visible: (top: 0, bottom: 416),
          shift: 396,
        ),
        const MenuPlace(left: 20, bottom: 812.0 - (321 + 396)),
      );
      expect(
        placeMenu(
          x: 20,
          y: 100,
          width: 220,
          height: 95,
          area: screen,
          view: (width: 400, height: 812),
          visible: (top: 0, bottom: 416),
          shift: 396,
        ),
        const MenuPlace(left: 20, top: 100.0 + 396),
      );
    });

    test('指标在范围左边外面：左缘至少留出边距', () {
      expect(
        placeMenu(x: -5, y: 100, width: 200, height: 300, area: screen, view: view),
        const MenuPlace(left: 8, top: 100),
      );
    });
  });

  group('backLabel', () {
    test('上一层的名称，四个字以内照写', () {
      expect(backLabel('更多'), '更多');
      expect(backLabel('整体状况'), '整体状况');
    });

    test('没有名称或太长时写「返回」', () {
      expect(backLabel(null), '返回');
      expect(backLabel('预览开发服务器'), '返回');
    });
  });
}
