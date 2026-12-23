// 介面大小與版面（網頁端 styles.css 的 --scale 與 useViewport.ts 的 MOBILE）。
// - 縮放：App 的數字照網頁端觸控裝置的介面大小寫（基準字號 13，縮放 13/14：12.5357 這類）。網頁端在滑鼠操作的
//   裝置（電腦）上基準是 14，字級、間距都是觸控的 14/13 倍：這裡整個畫面放大 14/13，不必每個數字寫兩份。
//   只有點擊大小不是照比例（觸控 34、滑鼠 32），電腦上的按鈕會大 2；電腦才有的部分（側欄的切換鍵、收起那一排）
//   照網頁端的數字乘 [desktopPx] 寫，放大後剛好。
// - 版面：寬度不到 768，或觸控裝置的高度不到 500（手機橫放）是手機版（會話欄是抽屜）；其餘是電腦版（會話欄
//   固定在左邊）。照放大前的寬度算，跟網頁端的 CSS 像素一樣。
import 'package:flutter/widgets.dart';

import '../platform/platform.dart';

/// 電腦版寫網頁端的 CSS 像素時乘這個（放大 14/13 之後剛好是那個數）。
const desktopPx = 13 / 14;

class UiScale extends StatelessWidget {
  const UiScale({super.key, required this.child, this.touch, this.size});

  final Widget child;

  /// 測試用：指定是不是觸控裝置。
  final bool? touch;

  /// 設定「外观」的介面字號（網頁端的 uiSize：觸控預設 13、滑鼠 14）：整個畫面照 字號／13 放大縮小。網頁端只縮放字級與
  /// 照字級算的尺寸，App 連固定的間距一起縮放。
  final int? size;

  /// 這一頁是手機版（會話欄是抽屜）嗎。
  static bool mobileOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_UiLayout>()?.mobile ?? MediaQuery.sizeOf(context).width < 768;

  /// 觸控為主的裝置嗎（網頁端的 `(pointer: coarse)`）：列高、按鈕照觸控的大小，沒有滑過的效果。
  static bool touchOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<_UiLayout>()?.touch ?? true;

  /// 整個畫面放大了幾倍（電腦版 14/13、改了介面字號時 字號／13）。平台的框（網頁預覽）照它縮回去：網頁端的 iframe
  /// 不跟著縮放。
  static double scaleOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<_UiLayout>()?.scale ?? 1;

  @override
  Widget build(BuildContext context) {
    final coarse = touch ?? coarsePointer;
    final media = MediaQuery.of(context);
    final size = media.size;
    final mobile = size.width < 768 || (coarse && size.height < 500);
    final scale = (this.size ?? (coarse ? 13 : 14)) / 13;
    if (coarse && scale == 1) {
      final normalized = media.textScaler == TextScaler.noScaling
          ? child
          : MediaQuery(data: media.copyWith(textScaler: TextScaler.noScaling), child: child);
      return _UiLayout(mobile: mobile, touch: true, scale: 1, child: normalized);
    }
    return _UiLayout(
      mobile: mobile,
      touch: coarse,
      scale: scale,
      child: MediaQuery(
        data: media.copyWith(
          size: size / scale,
          padding: media.padding / scale,
          viewPadding: media.viewPadding / scale,
          viewInsets: media.viewInsets / scale,
          devicePixelRatio: media.devicePixelRatio * scale,
          textScaler: TextScaler.noScaling,
        ),
        child: LayoutBuilder(
          // 縮小時 OverflowBox 自己仍只有原視窗大小，變換後底部與右側的子元件會畫在它的命中範圍外。
          // FittedBox 讓外框維持整個視窗、內容用縮放前的完整尺寸排版，繪製與觸控走同一個變換。
          builder: (context, box) => FittedBox(
            fit: BoxFit.fill,
            alignment: Alignment.topLeft,
            child: SizedBox(width: box.maxWidth / scale, height: box.maxHeight / scale, child: child),
          ),
        ),
      ),
    );
  }
}

class _UiLayout extends InheritedWidget {
  const _UiLayout({required this.mobile, required this.touch, required this.scale, required super.child});

  final bool mobile;
  final bool touch;
  final double scale;

  @override
  bool updateShouldNotify(_UiLayout old) => old.mobile != mobile || old.touch != touch || old.scale != scale;
}
