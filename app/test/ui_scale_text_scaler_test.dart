// Android 文字渲染根因修正的單元與元件測試：
// 1. UiScale 在所有分支（含觸控預設 13px scale==1、觸控自訂字號、電腦 14/13 縮放）皆將系統 MediaQuery.textScaler
//    歸一化為 TextScaler.noScaling，消除 Android 廠商 ROM 系統字級放大造成的固定行高半字截斷。
// 2. fonts.dart 在 Android 原生環境（systemFontsOverride != false）為打包字型的思源黑體子集追加系統 `sans-serif` 後備；
//    測試環境（systemFontsOverride == false）維持純 `['NotoSansSC']` 不影響基準截圖。
// 3. terminal_fit.dart 為淺下伸的自訂／系統等寬字型提供 `cjkDescentFloor` 保底，且六套打包等寬字型數值分毫不變。
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/terminal_fit.dart';
import 'package:tap_code/theme/font_data.dart';
import 'package:tap_code/theme/fonts.dart';
import 'package:tap_code/ui/ui_scale.dart';

void main() {
  testWidgets('UiScale 將外層系統放大 textScaler 一律歸一化為 TextScaler.noScaling', (tester) async {
    Future<TextScaler> measure({
      required bool touch,
      int? size,
      required TextScaler outerScaler,
    }) async {
      late TextScaler captured;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: MediaQueryData(
              size: const Size(390, 844),
              devicePixelRatio: 3.0,
              textScaler: outerScaler,
            ),
            child: UiScale(
              touch: touch,
              size: size,
              child: Builder(
                builder: (context) {
                  captured = MediaQuery.textScalerOf(context);
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );
      return captured;
    }

    // 觸控預設 13px（coarse && scale == 1）：ROM 放大 1.35x 仍歸一化為 noScaling。
    expect(
      await measure(touch: true, size: 13, outerScaler: const TextScaler.linear(1.35)),
      TextScaler.noScaling,
    );
    // 已是 noScaling 時亦維持 noScaling。
    expect(
      await measure(touch: true, size: 13, outerScaler: TextScaler.noScaling),
      TextScaler.noScaling,
    );
    // 觸控調大介面字號（scale != 1）：僅由 FittedBox 整體縮放，不疊加 textScaler 二次放大。
    expect(
      await measure(touch: true, size: 16, outerScaler: const TextScaler.linear(1.4)),
      TextScaler.noScaling,
    );
    // 電腦版（scale == 14/13）：同樣歸一化為 noScaling。
    expect(
      await measure(touch: false, outerScaler: const TextScaler.linear(1.25)),
      TextScaler.noScaling,
    );
  });

  test('Android 原生環境追加 sans-serif 系統後備字族，測試環境維持純 NotoSansSC', () {
    final prevPlatform = debugDefaultTargetPlatformOverride;
    final prevOverride = systemFontsOverride;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = prevPlatform;
      systemFontsOverride = prevOverride;
    });

    // 測試預設（systemFontsOverride == false）：即使目標平台為 Android，仍保持純 ['NotoSansSC']。
    systemFontsOverride = false;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(faceFor('system', system: false).fallback, const ['NotoSansSC']);
    expect(TapFaces.inter.style(13).fontFamilyFallback, const ['NotoSansSC']);

    // 真實 Android 執行期（systemFontsOverride == null）：追加 'sans-serif' 系統後備。
    systemFontsOverride = null;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(faceFor('system', system: false).fallback, const ['NotoSansSC', 'sans-serif']);
    expect(faceFor('inconsolata', system: false, mono: true).fallback, const ['NotoSansSC', 'sans-serif']);
    expect(faceFor('serif', system: false).fallback, const ['NotoSansSC', 'sans-serif']);
    expect(TapFaces.inter.style(13).fontFamilyFallback, const ['NotoSansSC', 'sans-serif']);

    // iOS／macOS 不追加 Android 的 'sans-serif'。
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(faceFor('inter', system: false).fallback, const ['NotoSansSC']);
  });

  test('terminal_fit 下伸保底保護淺下伸字型不切漢字底邊，且打包等寬字型數值不變', () {
    for (final entry in monoMetrics.entries) {
      expect(entry.value.descent, greaterThanOrEqualTo(cjkDescentFloor), reason: entry.key);
    }
    expect(cellSizeOf(12, 1.1, 3), (width: 6.0, height: 13.0));
    expect(cellBaseline(12, 13), 10.5);

    // 淺下伸自訂字型（descent 0.05 < 0.19）：下伸按 0.19 保底計算，避免漢字下緣被下一列背景裁切。
    const shallow = (ascent: 0.85, descent: 0.05, advance: 0.5);
    expect(cellSizeOf(12, 1.0, 1, metrics: shallow).height, (12 * 0.85).round() + (12 * cjkDescentFloor).round());
    expect(
      cellBaseline(12, 14, metrics: shallow),
      (14 - (12 * 0.85).roundToDouble() - (12 * cjkDescentFloor).roundToDouble()) / 2 + (12 * 0.85).roundToDouble(),
    );
  });
}
