// 主題包的表面（paint 型別的設計變數：漸層、主題自己的圖檔、none）與毛玻璃（--panel-backdrop），主題第三步。網頁端把值交給
// 瀏覽器的 background 與 backdrop-filter（styles.css 各元素寫了哪一個，見 ui/theme_surface.dart）；這裡照根元素上代換好的值
// （theme_look.dart 的 valueOf）解成 [CssPaint] 與 [ThemeBackdrop]：
// - 只有一個顏色的表面照 TapColors 裡的那個顏色畫（第一步已經解好），這裡是 null；認不得的寫法也是 null（照第一步算的、官方
//   寫法在這個主題裡的顏色）。`none` 是什麼都不畫（[CssPaint.empty]）。
// - --composer-ring、--greeting-paint 不在 TapColors 裡：只有一個顏色時也是 [CssPaint]；none 是 null（不畫光圈、問候照原樣）。
// - 官方的「默认」與沒寫這些變數的主題：每一項都是 null，各處照原本的畫法（畫面一點都不變）。
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import '../ui/css_paint.dart';
import 'css_value.dart';
import 'theme.dart';

/// 一個主題包在這一套深淺裡的表面與毛玻璃（解一次記在 [ThemeLook] 上）。
class ThemePaints {
  const ThemePaints._({
    this.id,
    this.app,
    this.session,
    this.sidebar,
    this.panel,
    this.buttonHover,
    this.composer,
    this.composerRing,
    this.greeting,
    this.backdrop,
  });

  /// 官方的「默认」：都照原本的畫法。
  static const official = ThemePaints._();

  static final _cache = Expando<ThemePaints>();

  /// 主題的 id（圖檔向它讀，見 state/theme_images.dart）；官方的「默认」是 null。
  final String? id;

  /// `--app-bg`：整個介面最底層（網頁端 html、body 的底）。
  final CssPaint? app;

  /// `--session-bg`：會話區（`.main`、`.session`、`.chat`；首頁也是一個會話區）。
  final CssPaint? session;

  /// `--sidebar-bg`：電腦的會話欄與收起的那一排（`.sidebar`、`.sidebar-rail`）。
  final CssPaint? sidebar;

  /// `--panel-bg`：對話框、推入的頁、選單、浮出的小框（`dialog.sheet`、`.context-menu`、`.option-menu`、`.status-pop`…）。
  final CssPaint? panel;

  /// `--button-hover-bg`：一般按鈕按著與滑過的底（`.button:active`、`.composer-pill:hover`）。
  final CssPaint? buttonHover;

  /// `--composer-bg`：輸入卡（`.composer`）。
  final CssPaint? composer;

  /// `--composer-ring`：輸入卡聚焦時沿著邊框的一圈（`.composer::after`）；none 是 null。
  final CssPaint? composerRing;

  /// `--greeting-paint`：新会话頁問候的漸層字（`.draft-hello` 的 background-clip: text）；none 是 null。
  final CssPaint? greeting;

  /// `--panel-backdrop`：面板後面的毛玻璃；none 是 null。
  final ThemeBackdrop? backdrop;

  /// 畫面上現在的主題（[TapTheme.look]）。
  static ThemePaints of(BuildContext context) {
    final look = TapTheme.of(context).look;
    return look == null ? official : forLook(look);
  }

  static ThemePaints forLook(ThemeLook look) => _cache[look] ??= _resolve(look);

  static ThemePaints _resolve(ThemeLook look) {
    /// 表面：漸層、圖檔與 none；只有一個顏色、認不得的是 null（照 TapColors）。
    CssPaint? surface(String token) {
      final value = look.valueOf(token);
      final paint = value == null ? null : CssPaint.background(value, dark: look.dark);
      return paint == null || paint.color != null ? null : paint;
    }

    /// 光圈、漸層字：none、認不得的是 null。
    CssPaint? overlay(String token) {
      final value = look.valueOf(token);
      final paint = value == null ? null : CssPaint.background(value, dark: look.dark);
      return paint == null || paint.empty ? null : paint;
    }

    final backdrop = look.valueOf('--panel-backdrop');
    return ThemePaints._(
      id: look.id,
      app: surface('--app-bg'),
      session: surface('--session-bg'),
      sidebar: surface('--sidebar-bg'),
      panel: surface('--panel-bg'),
      buttonHover: surface('--button-hover-bg'),
      composer: surface('--composer-bg'),
      composerRing: overlay('--composer-ring'),
      greeting: overlay('--greeting-paint'),
      backdrop: backdrop == null ? null : ThemeBackdrop.parse(backdrop),
    );
  }
}

/// `--panel-backdrop` 的濾鏡（網頁端 backdrop-filter）：blur()、saturate()、brightness()、contrast() 照寫的順序套用。blur 的值是
/// 高斯模糊的標準差（CSS 像素，跟 Flutter 的 sigma 一樣），其他三個是 Filter Effects 1 的顏色矩陣，在 sRGB 的值上算（跟
/// Chromium 一樣不先換成線性）。
class ThemeBackdrop {
  const ThemeBackdrop(this.steps);

  /// 每一步：函式名稱與值（blur 是 px，其他是倍數：50% 是 0.5）。
  final List<(String, double)> steps;

  /// 讀一個值；none 與認不得的寫法是 null（不畫毛玻璃）。
  static ThemeBackdrop? parse(String text) {
    final nodes = meaningful(parseCss(text.trim()));
    if (nodes.isEmpty || (nodes.length == 1 && nodes.single is CssWord)) return null;
    final steps = <(String, double)>[];
    for (final node in nodes) {
      if (node is! CssFunction) return null;
      final name = node.lower;
      final args = meaningful(node.nodes);
      if (args.length > 1) return null;
      switch (name) {
        case 'blur':
          final px = args.isEmpty ? 0.0 : cssPxOf(args.single);
          if (px == null || px < 0) return null;
          steps.add((name, px));
        case 'saturate' || 'brightness' || 'contrast':
          double? amount = 1;
          if (args.isNotEmpty) {
            final word = args.single is CssWord ? (args.single as CssWord).value : '';
            final percent = word.endsWith('%');
            final value = double.tryParse(percent ? word.substring(0, word.length - 1) : word);
            amount = value == null ? null : (percent ? value / 100 : value);
          }
          if (amount == null || amount < 0) return null;
          steps.add((name, amount));
        default:
          return null;
      }
    }
    return steps.isEmpty ? null : ThemeBackdrop(steps);
  }

  /// 套用的濾鏡；[strength]（0–1）是面板淡入的進度：模糊與顏色從沒有到全部（見 ui/theme_surface.dart 的 PanelBackdrop）。
  /// 模糊只取面板裡面的部分（bounded：外面的內容不會滲進來，跟瀏覽器把背景裁在面板裡再模糊一樣）。
  ImageFilterConfig config({double strength = 1}) {
    ImageFilterConfig? out;
    for (final (name, value) in steps) {
      final ImageFilterConfig step;
      if (name == 'blur') {
        final sigma = value * strength;
        step = ImageFilterConfig.blur(sigmaX: sigma, sigmaY: sigma, bounded: true);
      } else {
        step = ImageFilterConfig(ColorFilter.matrix(backdropMatrix(name, 1 + (value - 1) * strength)));
      }
      out = out == null ? step : ImageFilterConfig.compose(outer: step, inner: out);
    }
    return out!;
  }

  @override
  bool operator ==(Object other) => other is ThemeBackdrop && listEquals(other.steps, steps);

  @override
  int get hashCode => Object.hashAll(steps);
}

/// saturate()、brightness()、contrast() 的顏色矩陣（Flutter 的 ColorFilter.matrix：5×4，最後一欄的位移是 0–255）。
List<double> backdropMatrix(String name, double amount) => switch (name) {
  'saturate' => [
    0.213 + 0.787 * amount, 0.715 - 0.715 * amount, 0.072 - 0.072 * amount, 0, 0, //
    0.213 - 0.213 * amount, 0.715 + 0.285 * amount, 0.072 - 0.072 * amount, 0, 0, //
    0.213 - 0.213 * amount, 0.715 - 0.715 * amount, 0.072 + 0.928 * amount, 0, 0, //
    0, 0, 0, 1, 0,
  ],
  'brightness' => [
    amount, 0, 0, 0, 0, //
    0, amount, 0, 0, 0, //
    0, 0, amount, 0, 0, //
    0, 0, 0, 1, 0,
  ],
  _ => [
    amount, 0, 0, 0, (0.5 - 0.5 * amount) * 255, //
    0, amount, 0, 0, (0.5 - 0.5 * amount) * 255, //
    0, 0, amount, 0, (0.5 - 0.5 * amount) * 255, //
    0, 0, 0, 1, 0,
  ],
};
