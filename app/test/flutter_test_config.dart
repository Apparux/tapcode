// 截圖測試（golden）用的字型：flutter_test 預設把字畫成方塊，要先載入真的字型。跟 App 用同一套（pubspec.yaml 的
// fonts：Inconsolata、Inter、思源黑體的子集），測試裡要自己載入。設定「外观」能選的其他字體（assets/fonts/extra/）
// 也先載好：App 裡選了才載入，測試的假時間裡等不到載入完成。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/font_data.dart';
import 'package:tap_code/theme/fonts.dart';
import 'package:tap_code/ui/icon.dart' show preloadMascots;
import 'package:tap_code/ui/key_focus.dart' show KeyModality;

import 'test_now.dart';

/// 測試裡的 TextStyle 沒指定字型時用的內文字（見 goldens 的 `wrap`）。
const testSans = 'Inter';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fonts = {
    'Inconsolata': ['Inconsolata.ttf'],
    'Inter': ['Inter-400.ttf', 'Inter-500.ttf', 'Inter-600.ttf', 'Inter-700.ttf'],
    'NotoSansSC': ['NotoSansSC-400.otf', 'NotoSansSC-500.otf', 'NotoSansSC-600.ttf', 'NotoSansSC-700.otf'],
  };
  for (final MapEntry(key: family, value: files) in fonts.entries) {
    final loader = FontLoader(family);
    for (final file in files) {
      loader.addFont(rootBundle.load('assets/fonts/$file'));
    }
    await loader.load();
  }
  await FontAssets.loadAll(lazyFonts.keys);
  // 測試環境沒有系統字型：照 iOS 跑的元件測試也照打包的字型畫（要測系統字的照 TapFontScope 的 system 參數給）。
  systemFontsOverride = false;
  // 像素圖（吉祥物）先讀好：測試的假時間裡等不到資產讀完，剛建出來的那一隻（終端的浮水印）會是空的。
  await preloadMascots(rootBundle);
  // 鍵盤操作的記號是全域的（ui/key_focus.dart）：上一個測試按過鍵，下一個測試程式移過去的焦點不該畫出外框。
  setUp(KeyModality.instance.reset);
  // 測試裡的「現在」（test_now.dart 的 testNow）在每一項開始前取、結束後清掉：合併入口裡宣告時記下的時間會過期。
  setUp(startTestNow);
  tearDown(stopTestNow);
  await testMain();
}
