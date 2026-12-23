// Android 10+ 系統邊緣手勢排除區（logic/android_gesture_exclusion.dart）純計算測試：
// 驗證 200dp 單側硬上限於各種像素密度下皆嚴格成立、單手拇指中下段定位、鍵盤彈出上移、三鍵導覽免註冊與矮視窗夾限。
import 'dart:ui' show Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/android_gesture_exclusion.dart';

void main() {
  group('computeAndroidSidebarExclusion', () {
    test('各種像素密度（2.625 / 2.75 / 2.88 / 3.0 / 3.5）下實體像素高度嚴格 <= floor(200 * dpr)', () {
      for (final dpr in [1.0, 2.0, 2.625, 2.75, 2.88, 3.0, 3.5, 4.0]) {
        final plan = computeAndroidSidebarExclusion(
          physicalSize: Size(390 * dpr, 844 * dpr),
          devicePixelRatio: dpr,
          gestureLeftPx: 24 * dpr,
          gestureRightPx: 24 * dpr,
          paddingTopPx: 28 * dpr,
          paddingBottomPx: 24 * dpr,
          keyboardBottomPx: 0,
          excludeLeft: true,
          excludeRight: true,
        );
        expect(plan.isEmpty, isFalse, reason: 'dpr=$dpr');
        expect(plan.leftActive, isTrue);
        expect(plan.rightActive, isTrue);
        expect(plan.rectsPx.length, 2);

        final maxHeightPx = (200.0 * dpr).floor();
        for (final rect in plan.rectsPx) {
          expect(rect.height, lessThanOrEqualTo(maxHeightPx), reason: 'dpr=$dpr rect=$rect');
          expect(rect.height, greaterThan(0));
        }

        // 左矩形貼齊 0，右矩形貼齊視窗最右像素，寬度至少覆蓋 32dp。
        final left = plan.rectsPx.first;
        final right = plan.rectsPx.last;
        final widthPx = (390 * dpr).floor();
        final minWidthPx = (32.0 * dpr).ceil();
        expect(left.left, 0);
        expect(left.width, greaterThanOrEqualTo(minWidthPx));
        expect(right.right, widthPx);
        expect(right.width, greaterThanOrEqualTo(minWidthPx));

        // 位於頂欄安全區之下、底角安全區之上。
        expect(plan.topDp, greaterThanOrEqualTo(28 + 55.0));
        expect(plan.bottomDp, lessThanOrEqualTo(844 - (24 + 47.0)));
      }
    });

    test('allowsLeftBezelAt / allowsRightBezelAt 僅在已排除區間與對應側啟用時放行', () {
      final plan = computeAndroidSidebarExclusion(
        physicalSize: const Size(1170, 2532),
        devicePixelRatio: 3.0,
        gestureLeftPx: 72,
        gestureRightPx: 72,
        paddingTopPx: 84,
        paddingBottomPx: 72,
        keyboardBottomPx: 0,
        excludeLeft: true,
        excludeRight: false,
      );
      expect(plan.rectsPx.length, 1);
      expect(plan.leftActive, isTrue);
      expect(plan.rightActive, isFalse);

      final midDp = (plan.topDp + plan.bottomDp) / 2;
      expect(plan.allowsLeftBezelAt(midDp), isTrue);
      expect(plan.allowsLeftBezelAt(plan.topDp - 1), isFalse);
      expect(plan.allowsLeftBezelAt(plan.bottomDp + 1), isFalse);
      expect(plan.allowsRightBezelAt(midDp), isFalse);
    });

    test('軟體鍵盤彈出時排除帶自動上移至鍵盤上方且不超過 200dp', () {
      final closed = computeAndroidSidebarExclusion(
        physicalSize: const Size(1170, 2532),
        devicePixelRatio: 3.0,
        gestureLeftPx: 72,
        gestureRightPx: 72,
        paddingTopPx: 84,
        paddingBottomPx: 72,
        keyboardBottomPx: 0,
        excludeLeft: true,
        excludeRight: true,
      );
      final keyboardOpen = computeAndroidSidebarExclusion(
        physicalSize: const Size(1170, 2532),
        devicePixelRatio: 3.0,
        gestureLeftPx: 72,
        gestureRightPx: 72,
        paddingTopPx: 84,
        paddingBottomPx: 72,
        keyboardBottomPx: 990, // 330dp 鍵盤
        excludeLeft: true,
        excludeRight: true,
      );
      expect(keyboardOpen.isEmpty, isFalse);
      expect(keyboardOpen.bottomDp, lessThanOrEqualTo(844 - 330 - 12 + 0.5));
      expect(keyboardOpen.bottomDp, lessThan(closed.bottomDp));
      expect(keyboardOpen.rectsPx.first.height, lessThanOrEqualTo(600));
    });

    test('三鍵導覽（gestureInsets 為 0）或兩側皆關閉時回傳空方案，不發送多餘排除區', () {
      final threeButton = computeAndroidSidebarExclusion(
        physicalSize: const Size(1080, 2400),
        devicePixelRatio: 3.0,
        gestureLeftPx: 0,
        gestureRightPx: 0,
        paddingTopPx: 72,
        paddingBottomPx: 144,
        keyboardBottomPx: 0,
        excludeLeft: true,
        excludeRight: true,
      );
      expect(threeButton.isEmpty, isTrue);

      final noneWanted = computeAndroidSidebarExclusion(
        physicalSize: const Size(1080, 2400),
        devicePixelRatio: 3.0,
        gestureLeftPx: 72,
        gestureRightPx: 72,
        paddingTopPx: 72,
        paddingBottomPx: 72,
        keyboardBottomPx: 0,
        excludeLeft: false,
        excludeRight: false,
      );
      expect(noneWanted.isEmpty, isTrue);
    });

    test('橫屏或分屏矮視窗自動縮減高度，極小畫中畫視窗安全退回空方案', () {
      final shortLandscape = computeAndroidSidebarExclusion(
        physicalSize: const Size(2400, 720), // 800×240dp @ 3x
        devicePixelRatio: 3.0,
        gestureLeftPx: 72,
        gestureRightPx: 72,
        paddingTopPx: 48,
        paddingBottomPx: 48,
        keyboardBottomPx: 0,
        excludeLeft: true,
        excludeRight: true,
      );
      expect(shortLandscape.isEmpty, isFalse);
      expect(shortLandscape.rectsPx.first.top, greaterThanOrEqualTo(48));
      expect(shortLandscape.rectsPx.first.bottom, lessThanOrEqualTo(720 - 48));
      expect(shortLandscape.rectsPx.first.height, lessThanOrEqualTo(600));

      final tinyPip = computeAndroidSidebarExclusion(
        physicalSize: const Size(400, 120), // 僅 40dp 高 @ 3x，扣留白後不足 32dp
        devicePixelRatio: 3.0,
        gestureLeftPx: 72,
        gestureRightPx: 72,
        paddingTopPx: 48,
        paddingBottomPx: 48,
        keyboardBottomPx: 0,
        excludeLeft: true,
        excludeRight: true,
      );
      expect(tinyPip.isEmpty, isTrue);
    });
  });
}
