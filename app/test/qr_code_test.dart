// 设备与登录 → 生成二维码的二維碼（lib/pages/settings/qr_code.dart）：外框照網頁端 `.qr-code`（settings-device-qr 情境，
// border-box 規則）：`<svg width=184>` 是 border-box，內距 6 與框 1 算在 184 裡，黑白格畫在 170 見方的那一塊。以前 App
// 把格子區畫成 184，外框 198。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/settings/qr_code.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;

Widget _app({required bool touch}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: touch,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: const Align(
    alignment: Alignment.topLeft,
    child: QrCodeView(text: 'http://127.0.0.1:3001/#/pair/abcdefgh', size: 184, label: '用手机相机扫这个二维码'),
  ),
);

void main() {
  for (final touch in [true, false]) {
    testWidgets('外框 184 見方（含內距 6 與框 1），格子區 170（${touch ? '手機' : '電腦'}）', (tester) async {
      tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_app(touch: touch));
      // 電腦上整個畫面放大過 14/13：畫面上的大小就是網頁端的 CSS 像素。
      final frame = tester.getRect(find.bySemanticsLabel('用手机相机扫这个二维码'));
      expect(frame.width, moreOrLessEquals(184, epsilon: 0.01));
      expect(frame.height, moreOrLessEquals(184, epsilon: 0.01));
      final grid = tester.getRect(
        find.descendant(of: find.byType(QrCodeView), matching: find.byType(CustomPaint)).last,
      );
      expect(grid.width, moreOrLessEquals(170, epsilon: 0.01));
      expect(grid.left - frame.left, moreOrLessEquals(7, epsilon: 0.01));
      expect(grid.top - frame.top, moreOrLessEquals(7, epsilon: 0.01));
    });
  }
}
