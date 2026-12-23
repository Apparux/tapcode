// CSS 的 box-shadow 裡 inset 的那幾層（主題包的 `--shadow-float: inset 0 1px 0 …, 0 16px 40px …` 這類，液态玻璃的上緣亮線）：
// Flutter 的 BoxShadow 只畫在框外，inset 的照 CSS Backgrounds 3 §7.1 畫：在框裡（padding box，照圓角）、底色之上、框線之下，
// 形狀是「padding box 往外都不透明」照位移移過去、照擴散縮進來，再照模糊糊開。
//
// 用法：本來寫 `BoxDecoration(…, boxShadow: shadows.shadowFloat)` 的地方接 `.withInset(shadows.floatInset)`；主題沒有 inset 的
// 那幾層（官方的「默认」）時就是原本的 BoxDecoration，畫面一點都不變。有 inset 的（液态玻璃這類半透明的面）連框外的陰影也照
// CSS 畫：只畫在框外（BoxDecoration 畫在整塊底下，半透明的底會透出一塊灰），擴散時圓角照 CSS 的算法加大。
// 主題第三步的表面（ui/theme_surface.dart 的 surfaceDecoration：漸層、圖檔的底，半透明又有陰影的底）也用這一個：框外的陰影、
// 底、inset、框線照同一套畫，不另外畫一次。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../state/theme_images.dart';
import '../ui/css_paint.dart';
import 'tokens.dart';

/// 各設計變數 inset 的那幾層（TapShadows.insets；官方的都是空的）。
extension TapShadowInsets on TapShadows {
  /// `--shadow-float`：浮起的元件（小框、輸入卡上方的卡片）。
  List<BoxShadow> get floatInset => insetOf('--shadow-float');

  /// `--shadow-overlay`：蓋在畫面上的層（選單、對話框、提醒）。
  List<BoxShadow> get overlayInset => insetOf('--shadow-overlay');

  /// `--composer-shadow`：輸入卡。
  List<BoxShadow> get composerInset => insetOf('--composer-shadow');

  /// `--card-shadow`：設定頁的卡片。
  List<BoxShadow> get cardInset => insetOf('--card-shadow');

  /// `--button-shadow`：一般按鈕。
  List<BoxShadow> get buttonInset => insetOf('--button-shadow');

  /// `--bubble-shadow`：你的訊息氣泡。
  List<BoxShadow> get bubbleInset => insetOf('--bubble-shadow');
}

/// 主題的陰影（框外的那幾層）：空的（官方的 none）是 null，BoxDecoration 照原本的不畫。
extension ThemeShadowList on List<BoxShadow> {
  List<BoxShadow>? get orNull => isEmpty ? null : this;
}

/// 一塊加上主題的一組陰影（`box-shadow: var(--card-shadow)` 這類）：框外的接在原本的後面，inset 的照 CSS 畫在框裡；官方是
/// none 時就是原本的（畫面不變）。電腦上照 CSS 像素乘 [scale]。
extension ThemeShadowBox on BoxDecoration {
  Decoration shadowed(List<BoxShadow> outer, List<BoxShadow> inset, {double scale = 1}) {
    final box = outer.isEmpty ? this : copyWith(boxShadow: [...?boxShadow, ...scaledShadows(outer, scale)]);
    return insetBox(box, scaledShadows(inset, scale));
  }

  /// 框外的陰影已經寫在 boxShadow 裡（`shadows.shadowFloat` 這類）：再加上同一個變數 inset 的那幾層（`shadows.floatInset`）。
  Decoration withInset(List<BoxShadow> inset) => insetBox(this, inset);
}

/// [box] 加上 inset 的那幾層；[insets] 是空的時就是 [box]。
Decoration insetBox(BoxDecoration box, List<BoxShadow> insets) => insets.isEmpty ? box : InsetDecoration(box, insets);

/// 照 [scale] 放大每一層（電腦上固定的 CSS 像素乘 desktopPx）。
List<BoxShadow> scaledShadows(List<BoxShadow> shadows, double scale) =>
    scale == 1 ? shadows : [for (final shadow in shadows) shadow.scale(scale)];

/// 一個 BoxDecoration 照 CSS 畫：框外的陰影（只畫在框外）、底（[paint] 的漸層與圖檔，或 [box] 的顏色）、[insets]、[box] 的框線。
@immutable
class InsetDecoration extends Decoration {
  const InsetDecoration(this.box, this.insets, {this.paint, this.theme, this.viewport = Size.zero, this.px = 1});

  final BoxDecoration box;
  final List<BoxShadow> insets;

  /// 主題的底（paint 型別的變數：漸層、主題自己的圖檔、none；見 theme/theme_paint.dart）：有的話照 background-clip: border-box
  /// 鋪滿整塊（含框線底下）；[box] 的顏色是圖檔還沒讀到、讀不到時的後備。
  final CssPaint? paint;

  /// [paint] 的圖檔是哪個主題的（向 state/theme_images.dart 讀）。
  final String? theme;

  /// 畫面的大小（漸層的 vw、vh、vmin、vmax 照它算）。
  final Size viewport;

  /// 一個 CSS 像素在這裡的長度（[paint] 裡寫的 px；電腦版整個畫面放大 14/13，是 13/14）。
  final double px;

  @override
  EdgeInsetsGeometry get padding => box.padding;

  @override
  bool get isComplex => true;

  @override
  Path getClipPath(Rect rect, TextDirection textDirection) => box.getClipPath(rect, textDirection);

  @override
  bool hitTest(Size size, Offset position, {TextDirection? textDirection}) =>
      box.hitTest(size, position, textDirection: textDirection);

  @override
  Decoration? lerpFrom(Decoration? a, double t) => switch (a) {
    InsetDecoration() => _lerp(a, this, t),
    BoxDecoration() => _lerp(InsetDecoration(a, const []), this, t),
    null => _lerp(null, this, t),
    _ => super.lerpFrom(a, t),
  };

  @override
  Decoration? lerpTo(Decoration? b, double t) => switch (b) {
    InsetDecoration() => _lerp(this, b, t),
    BoxDecoration() => _lerp(this, InsetDecoration(b, const []), t),
    null => _lerp(this, null, t),
    _ => super.lerpTo(b, t),
  };

  /// 補間（輸入卡聚焦時框色、光暈的動畫）：底照 t 換邊；中途一直照 CSS 畫（框外的陰影不會在中途透進半透明的底）。
  static Decoration _lerp(InsetDecoration? a, InsetDecoration? b, double t) {
    final box = BoxDecoration.lerp(a?.box, b?.box, t) ?? const BoxDecoration();
    final insets = BoxShadow.lerpList(a?.insets ?? const [], b?.insets ?? const [], t) ?? const <BoxShadow>[];
    final near = t < 0.5 ? (a ?? b) : (b ?? a);
    // 跟沒有樣子的一端（null）補間、又沒有主題的底與 inset 時，就是一般的 BoxDecoration。
    if ((a == null || b == null) && near?.paint == null && insets.isEmpty) return box;
    return InsetDecoration(
      box,
      insets,
      paint: near?.paint,
      theme: near?.theme,
      viewport: near?.viewport ?? Size.zero,
      px: near?.px ?? 1,
    );
  }

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) => _InsetPainter(this, onChanged);

  @override
  bool operator ==(Object other) =>
      other is InsetDecoration &&
      other.box == box &&
      _sameShadows(other.insets, insets) &&
      identical(other.paint, paint) &&
      other.theme == theme &&
      other.viewport == viewport &&
      other.px == px;

  @override
  int get hashCode => Object.hash(box, Object.hashAll(insets), paint, theme, viewport, px);
}

bool _sameShadows(List<BoxShadow> a, List<BoxShadow> b) {
  if (a.length != b.length) return false;
  for (var index = 0; index < a.length; index++) {
    if (a[index] != b[index]) return false;
  }
  return true;
}

class _InsetPainter extends BoxPainter {
  _InsetPainter(this._decoration, super.onChanged)
    : _base = BoxDecoration(
        color: _decoration.box.color,
        image: _decoration.box.image,
        gradient: _decoration.box.gradient,
        borderRadius: _decoration.box.borderRadius,
        backgroundBlendMode: _decoration.box.backgroundBlendMode,
        shape: _decoration.box.shape,
      ).createBoxPainter(onChanged);

  final InsetDecoration _decoration;

  /// 底色、底圖（框外的陰影與框線另外畫）。
  final BoxPainter _base;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    final size = configuration.size;
    if (size == null) return;
    final rect = offset & size;
    final direction = configuration.textDirection ?? TextDirection.ltr;
    final box = _decoration.box;
    final outer = box.shape == BoxShape.circle
        ? RRect.fromRectAndRadius(
            Rect.fromCircle(center: rect.center, radius: rect.shortestSide / 2),
            Radius.circular(rect.shortestSide / 2),
          )
        : (box.borderRadius?.resolve(direction) ?? BorderRadius.zero).toRRect(rect);
    // 框外的陰影：只畫在框外（CSS 照 border box 裁掉裡面那一塊）。
    final shadows = box.boxShadow;
    if (shadows != null && shadows.isNotEmpty) {
      final reach = shadows.fold<double>(
        1,
        (most, shadow) =>
            math.max(most, shadow.blurRadius * 3 + shadow.offset.distance + shadow.spreadRadius.abs() + 1),
      );
      canvas.save();
      canvas.clipPath(
        Path()
          ..fillType = PathFillType.evenOdd
          ..addRect(outer.outerRect.inflate(reach))
          ..addRRect(outer),
      );
      for (final shadow in shadows) {
        canvas.drawRRect(_spread(outer.shift(shadow.offset), shadow.spreadRadius), shadow.toPaint());
      }
      canvas.restore();
    }
    // 底：主題的漸層、圖檔（照圓角裁，鋪滿整塊），圖檔還沒讀到、讀不到時照顏色（讀好了重畫）。
    final paint = _decoration.paint;
    final theme = _decoration.theme;
    CssImage? lookup(String url) => theme == null ? null : ThemeImages.shared.lookup(theme, url);
    if (paint != null && paint.ready(lookup)) {
      canvas.save();
      canvas.clipRRect(outer);
      paint.paint(canvas, rect, _decoration.viewport, image: lookup, px: _decoration.px);
      canvas.restore();
    } else {
      if (paint != null) _listen();
      _base.paint(canvas, offset, configuration);
    }
    final inner = _paddingBox(outer, box.border?.dimensions.resolve(direction) ?? EdgeInsets.zero);
    if (inner.width > 0 && inner.height > 0) {
      canvas.save();
      canvas.clipRRect(inner);
      for (final shadow in _decoration.insets) {
        final paint = shadow.toPaint();
        // 洞是 padding box 照位移移過去、照擴散縮進來（圓角跟著減，最小 0）；洞外面到看得見的範圍都是陰影。
        final hole = inner.shift(shadow.offset).deflate(shadow.spreadRadius);
        final reach = shadow.blurRadius * 2 + shadow.offset.distance + shadow.spreadRadius.abs() + 1;
        final path = Path()
          ..fillType = PathFillType.evenOdd
          ..addRect(inner.outerRect.inflate(reach));
        if (hole.width > 0 && hole.height > 0) path.addRRect(hole);
        canvas.drawPath(path, paint);
      }
      canvas.restore();
    }
    box.border?.paint(
      canvas,
      rect,
      shape: box.shape,
      borderRadius: box.borderRadius?.resolve(direction),
      textDirection: direction,
    );
  }

  /// 框外陰影的形狀（CSS Backgrounds 3 的 spread）：往外擴 [spread]，圓角跟著加；圓角比擴散小時照
  /// `r + spread × (1 + (r / spread − 1)³)`（圓角是 0 的照舊是直角）；往內縮時圓角跟著減，最小 0。
  static RRect _spread(RRect shape, double spread) {
    if (spread == 0) return shape;
    if (spread < 0) return shape.inflate(spread);
    double grow(double radius) {
      if (radius >= spread) return radius + spread;
      final ratio = radius / spread - 1;
      return radius + spread * (1 + ratio * ratio * ratio);
    }

    final rect = shape.outerRect.inflate(spread);
    return RRect.fromRectAndCorners(
      rect,
      topLeft: Radius.elliptical(grow(shape.tlRadiusX), grow(shape.tlRadiusY)),
      topRight: Radius.elliptical(grow(shape.trRadiusX), grow(shape.trRadiusY)),
      bottomRight: Radius.elliptical(grow(shape.brRadiusX), grow(shape.brRadiusY)),
      bottomLeft: Radius.elliptical(grow(shape.blRadiusX), grow(shape.blRadiusY)),
    );
  }

  /// border box 往內扣掉框線的寬（CSS 的 padding box：每個角的半徑各減那兩邊的框寬，最小 0）。
  static RRect _paddingBox(RRect outer, EdgeInsets border) {
    if (border == EdgeInsets.zero) return outer;
    Radius shrink(Radius radius, double x, double y) =>
        Radius.elliptical(math.max(0, radius.x - x), math.max(0, radius.y - y));
    return RRect.fromLTRBAndCorners(
      outer.left + border.left,
      outer.top + border.top,
      outer.right - border.right,
      outer.bottom - border.bottom,
      topLeft: shrink(outer.tlRadius, border.left, border.top),
      topRight: shrink(outer.trRadius, border.right, border.top),
      bottomRight: shrink(outer.brRadius, border.right, border.bottom),
      bottomLeft: shrink(outer.blRadius, border.left, border.bottom),
    );
  }

  var _listening = false;

  void _listen() {
    if (_listening || onChanged == null) return;
    _listening = true;
    ThemeImages.shared.addListener(onChanged!);
  }

  @override
  void dispose() {
    if (_listening) ThemeImages.shared.removeListener(onChanged!);
    _base.dispose();
    super.dispose();
  }
}
