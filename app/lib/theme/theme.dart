// 主題：官方的「默认」的顏色與尺寸來自 tokens.dart（從網頁端量的）；主題商店的主題包照 theme_look.dart 解成實際的顏色與陰影
// （設計變數與跟著 CLI 換的配色）。這裡負責挑淺色或深色、往下傳；字的樣式（TapText）與字體在 fonts.dart。
// 對應網頁端的 web/src/styles.css（:root 與 :root[data-scheme='dark']）與 web/src/theme.ts。

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'fonts.dart';
import 'theme_look.dart';
import 'theme_sizes.dart';
import 'tokens.dart';

export 'fonts.dart';
export 'inset_shadow.dart';
export 'theme_look.dart' show ThemeLook, ThemePack, TerminalTones;
export 'theme_sizes.dart' show TapMotion, TapType, TextCase, innerRadius, pillShape;
export 'tokens.dart';

/// 等寬字的字型（網頁端 `--mono` 的第一個；設定「外观」選的等寬字體，見 fonts.dart）。
String get monoFamily => TapText.code.family;

/// 網頁端的 `--ease`：官方 cubic-bezier(0.22, 1, 0.36, 1)，主題可以改（theme_sizes.dart）。不要存在 static 或 const 裡。
Curve get tapEase => TapMotion.ease;

/// 依深淺色與平台產生系統列（狀態列與 Android 導覽列）樣式。
/// Android 設為透明狀態列與透明導覽列，並使圖示明暗隨主題切換，避免 `SystemUiOverlayStyle.dark`
/// 內建的黑色導覽列底色在淺色主題下突兀；其他平台維持原狀。
SystemUiOverlayStyle systemOverlayStyle({required bool dark, TargetPlatform? platform}) {
  final base = dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark;
  if (kIsWeb || (platform ?? defaultTargetPlatform) != TargetPlatform.android) {
    return base;
  }
  final icons = dark ? Brightness.light : Brightness.dark;
  return base.copyWith(
    statusBarColor: const Color(0x00000000),
    statusBarIconBrightness: icons,
    systemNavigationBarColor: const Color(0x00000000),
    systemNavigationBarDividerColor: const Color(0x00000000),
    systemNavigationBarIconBrightness: icons,
    systemNavigationBarContrastEnforced: false,
  );
}

/// 往下傳現在的顏色（跟著系統的深淺色）。
class TapTheme extends InheritedWidget {
  const TapTheme({
    super.key,
    required this.colors,
    required this.shadows,
    required this.dark,
    this.tones,
    this.look,
    required super.child,
  });

  final TapColors colors;
  final TapShadows shadows;
  final bool dark;

  /// 主題帶了終端配色、這台裝置也要用時，只用樣式上色的地方（命令區塊、命令預覽、複製文字的面板…）的終端顏色（網頁端
  /// 根元素的 --tc-*）；官方的「默认」與關掉「终端配色」時是 null，各處照原本寫死的顏色。
  final TerminalTones? tones;

  /// 用的主題包解出來的樣子（官方的「默认」是 null）：寫了自己 harness 的那一塊（會話欄的一列、分頁）照它換色。
  final ThemeLook? look;

  /// 換掉幾項、包住另一棵（推入的頁面照打開時記下的、輸入權在另一台時的輸入卡）；其他照這一份。
  TapTheme copyWith({required Widget child, TapColors? colors, TapShadows? shadows, Key? key}) => TapTheme(
    key: key,
    colors: colors ?? this.colors,
    shadows: shadows ?? this.shadows,
    dark: dark,
    tones: tones,
    look: look,
    child: child,
  );

  /// 抽屜、選單後面的遮罩（淺色暖黑 0.32、深色黑色 0.55）。
  Color get scrim => dark ? const Color(0x8c000000) : const Color(0x52141413);

  /// 照系統的深淺色挑一組顏色。
  static TapTheme of(BuildContext context) {
    final theme = context.dependOnInheritedWidgetOfExactType<TapTheme>();
    assert(theme != null, '畫面外層沒有 TapTheme');
    return theme!;
  }

  static TapColors colorsOf(BuildContext context) => of(context).colors;

  /// 只用樣式上色的地方的終端顏色（網頁端的 --tc-*）；官方的「默认」與沒用主題的終端配色時是 null。
  static TerminalTones? tonesOf(BuildContext context) => of(context).tones;

  /// 推入的頁面、對話框用：外層有主題就照現在的（設定裡換了深淺、系統換了深淺色，開著的頁面跟著換），沒有時
  /// （測試把主題只包在首頁裡）照打開時記下的 [opened]。
  static TapTheme liveOf(BuildContext context, TapTheme opened) =>
      context.dependOnInheritedWidgetOfExactType<TapTheme>() ?? opened;

  @override
  bool updateShouldNotify(TapTheme oldWidget) =>
      oldWidget.colors != colors ||
      oldWidget.shadows != shadows ||
      oldWidget.dark != dark ||
      oldWidget.tones != tones ||
      oldWidget.look != look;
}

/// 跟著系統的深淺色包一層 TapTheme（網頁端 theme.ts 的 applyTheme）。
class TapThemeScope extends StatelessWidget {
  const TapThemeScope({
    super.key,
    required this.child,
    this.brightness,
    this.variant,
    this.pack,
    this.terminal = true,
    this.harness,
  });

  final Widget child;

  /// 測試與預覽用：指定淺色或深色，不跟系統。
  final Brightness? brightness;

  /// 用的那一套深淺（light、dark、system；沒給是跟著系統）：官方的「默认」是設定「外观」選的，主題包是它的主題頁選的。
  final String? variant;

  /// 用的主題包（驗證過的）；null 是官方的「默认」。只有一套深淺的主題包一律用那一套。
  final ThemePack? pack;

  /// 主題包帶了終端配色時，這台裝置要不要讓終端也換成它（主題頁的「终端配色」）。
  final bool terminal;

  /// 現在的 harness（正在看的會話、新会话頁選的 CLI；網頁端根元素的 data-harness）：主題包為它寫了一組顏色時整個畫面照它。
  final String? harness;

  /// 測試用：沒給 [pack]、[harness] 時用這兩個（同一批截圖測試的畫面換成主題包畫；test/theme_pack_test.dart）。
  @visibleForTesting
  static ThemePack? debugPack;
  @visibleForTesting
  static String? debugHarness;

  @override
  Widget build(BuildContext context) {
    final pack = this.pack ?? debugPack;
    final harness = this.harness ?? debugHarness;
    final chosen = switch (variant) {
      'light' => Brightness.light,
      'dark' => Brightness.dark,
      _ => null,
    };
    final wanted = (brightness ?? chosen ?? MediaQuery.platformBrightnessOf(context)) == Brightness.dark;
    final schemes = pack?.build.schemes ?? const <String>[];
    final dark = schemes.length == 1 ? schemes.single == 'dark' : wanted;
    final look = pack?.look(dark: dark, terminal: terminal, harness: harness);
    final colors = look?.colors ?? (dark ? TapColors.dark : TapColors.light);
    // 圓角、字重、動畫這類（theme_sizes.dart）：這裡讀不到換好的，要用的照 metrics。
    final metrics = metricsOf(look);
    // 狀態列與導覽列的字色跟著深淺色；沒有 Material 時字預設會畫上黃色的除錯底線，這裡給一個正常的預設字樣式。
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: systemOverlayStyle(dark: dark),
      child: TapTheme(
        colors: colors,
        shadows: look?.shadows ?? (dark ? TapShadows.dark : TapShadows.light),
        dark: dark,
        tones: look?.tones,
        look: look,
        child: ThemeMetricsScope(
          metrics: metrics,
          child: DefaultSelectionStyle(
            cursorColor: colors.brand,
            selectionColor: colors.selectionBg,
            child: DefaultTextStyle(
              style: TextStyle(
                color: colors.fg,
                fontSize: 13,
                fontFamily: TapText.sansFamily,
                fontFamilyFallback: TapText.sansFallback,
                decoration: TextDecoration.none,
              ),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}
