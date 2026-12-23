// 接縫對齊實體像素：常駐區域之間的 1px 接縫（會話欄右緣、頂欄與分頁列的底邊、會話欄底欄的上緣）。
//
// - 為什麼：電腦版整個畫面放大 14/13（ui/ui_scale.dart），1 個邏輯像素在 1、2 倍螢幕上是 1.08、2.15 個實體像素，在 1.25、
//   1.5 倍螢幕上是 1.35、1.62 個；BoxDecoration 的框照邏輯座標畫，線落在兩個像素之間，分到兩個像素上變淡、發糊。
// - 怎麼做：畫的時候照整個畫面的變換（含 14/13 與螢幕倍率）換算成實體像素：粗細取整數個像素（照 Chrome 畫 1px 框的做法，
//   無條件捨去、至少 1 個），位置往元件裡面對齊像素的格線；元件的邊落在像素中間時，子元件的繪製裁在線的外緣。有旋轉或
//   斜切時照原本的邏輯座標畫。
// - 版面不變：Container 照框的寬留位置，原本的框換成透明的佔位（[PixelSeams.placeholder]），線另外畫在同一個位置。
// - 只用在不隨捲動移動的常駐區域：捲動時只換父層的位移、不重畫，算好的對齊會跟著跑掉。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'theme_part.dart';

/// 在 [child] 上照 [border] 畫對齊實體像素的直線接縫（每一邊照自己的顏色與粗細）。
class PixelSeams extends SingleChildRenderObjectWidget {
  const PixelSeams({super.key, required this.border, super.child});

  final Border border;

  /// 版面照舊、但不畫的框：每一邊換成同寬的透明線（Container 照框的寬留位置）。
  static Border placeholder(Border border) {
    BorderSide clear(BorderSide side) =>
        side.width > 0 && side.style != BorderStyle.none ? side.copyWith(color: const Color(0x00000000)) : side;
    return Border(
      top: clear(border.top),
      right: clear(border.right),
      bottom: clear(border.bottom),
      left: clear(border.left),
    );
  }

  /// 螢幕的倍率（沒有放大 14/13 的那一份：整個畫面的縮放另外從變換裡取）。依賴 MediaQuery 的倍率，換螢幕時重建。
  static double _ratioOf(BuildContext context) {
    MediaQuery.maybeDevicePixelRatioOf(context);
    return View.maybeOf(context)?.devicePixelRatio ?? 1;
  }

  @override
  RenderPixelSeams createRenderObject(BuildContext context) =>
      RenderPixelSeams(border: border, devicePixelRatio: _ratioOf(context));

  @override
  void updateRenderObject(BuildContext context, RenderPixelSeams renderObject) {
    renderObject
      ..border = border
      ..devicePixelRatio = _ratioOf(context);
  }
}

/// 主題的表面（[PartSurface]）有直線的框時，框改由 [PixelSeams] 畫：[build] 拿到不畫框的 Decoration（佔位照舊）。
/// 有圓角或是圓形時照原本的畫（直線的接縫畫不出圓角）。
Widget pixelSeamed(BuildContext context, PartSurface surface, Widget Function(Decoration decoration) build) {
  final border = surface.border;
  final straight =
      surface.shape == BoxShape.rectangle && (surface.radius == null || surface.radius == BorderRadius.zero);
  if (border == null || !straight) return build(surface.decoration(context));
  return PixelSeams(
    border: border,
    child: build(surface.withBorder(PixelSeams.placeholder(border)).decoration(context)),
  );
}

typedef _Grid = ({
  double Function(double device) x,
  double Function(double device) y,
  double sx,
  double sy,
  double left,
  double top,
  double right,
  double bottom,
});

class RenderPixelSeams extends RenderProxyBox {
  RenderPixelSeams({required this._border, required this._devicePixelRatio, RenderBox? child}) : super(child);

  Border get border => _border;
  Border _border;
  set border(Border value) {
    if (value == _border) return;
    _border = value;
    markNeedsPaint();
  }

  double get devicePixelRatio => _devicePixelRatio;
  double _devicePixelRatio;
  set devicePixelRatio(double value) {
    if (value == _devicePixelRatio) return;
    _devicePixelRatio = value;
    markNeedsPaint();
  }

  final _clip = LayerHandle<ClipRectLayer>();

  @override
  void paint(PaintingContext context, Offset offset) {
    final transform = getTransformTo(null);
    final clip = child == null ? null : clipRect(size, transform, devicePixelRatio, border);
    if (clip == null) {
      _clip.layer = null;
      super.paint(context, offset);
    } else {
      _clip.layer = context.pushClipRect(needsCompositing, offset, clip, super.paint, oldLayer: _clip.layer);
    }
    final canvas = context.canvas;
    for (final (side, rect) in seamRects(size, transform, devicePixelRatio, border)) {
      canvas.drawRect(rect.shift(offset), Paint()..color = side.color);
    }
  }

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }

  static bool _visible(BorderSide side) => side.width > 0 && side.style != BorderStyle.none && side.color.a > 0;

  /// 對齊實體像素的格線：[transform] 是元件到整個畫面的邏輯座標（[RenderObject.getTransformTo] 傳 null），[ratio] 是螢幕的倍率。
  /// 外框往元件裡面取整：線落在元件之內，不會超出邊緣、被之後才畫的鄰居蓋掉一部分。有旋轉、斜切或透視時是 null。
  static _Grid? _gridOf(Size size, Matrix4 transform, double ratio) {
    final m = transform.storage;
    final sx = m[0] * ratio;
    final sy = m[5] * ratio;
    final tx = m[12] * ratio;
    final ty = m[13] * ratio;
    if (m[1] != 0 || m[4] != 0 || m[3] != 0 || m[7] != 0 || sx <= 0 || sy <= 0) return null;
    const eps = 1e-6;
    return (
      x: (double device) => (device - tx) / sx,
      y: (double device) => (device - ty) / sy,
      sx: sx,
      sy: sy,
      left: (tx - eps).ceilToDouble(),
      top: (ty - eps).ceilToDouble(),
      right: (sx * size.width + tx + eps).floorToDouble(),
      bottom: (sy * size.height + ty + eps).floorToDouble(),
    );
  }

  /// 每一條接縫在元件裡的位置：粗細取整數個實體像素（無條件捨去、至少 1 個），邊對齊實體像素的格線。
  @visibleForTesting
  static List<(BorderSide, Rect)> seamRects(Size size, Matrix4 transform, double ratio, Border border) {
    final out = <(BorderSide, Rect)>[];
    final g = _gridOf(size, transform, ratio);
    // 只處理平移加縮放：有旋轉、斜切或透視時照邏輯座標畫（與 BoxDecoration 相同）。
    if (g == null) {
      if (_visible(border.top)) out.add((border.top, Rect.fromLTWH(0, 0, size.width, border.top.width)));
      if (_visible(border.bottom)) {
        out.add((border.bottom, Rect.fromLTWH(0, size.height - border.bottom.width, size.width, border.bottom.width)));
      }
      if (_visible(border.left)) out.add((border.left, Rect.fromLTWH(0, 0, border.left.width, size.height)));
      if (_visible(border.right)) {
        out.add((border.right, Rect.fromLTWH(size.width - border.right.width, 0, border.right.width, size.height)));
      }
      return out;
    }
    final (:x, :y, :sx, :sy, :left, :top, :right, :bottom) = g;
    int pixels(double width, double scale) => math.max(1, (width * scale + 1e-6).floor());
    if (_visible(border.top)) {
      final n = pixels(border.top.width, sy);
      out.add((border.top, Rect.fromLTRB(x(left), y(top), x(right), y(top + n))));
    }
    if (_visible(border.bottom)) {
      final n = pixels(border.bottom.width, sy);
      out.add((border.bottom, Rect.fromLTRB(x(left), y(bottom - n), x(right), y(bottom))));
    }
    if (_visible(border.left)) {
      final n = pixels(border.left.width, sx);
      out.add((border.left, Rect.fromLTRB(x(left), y(top), x(left + n), y(bottom))));
    }
    if (_visible(border.right)) {
      final n = pixels(border.right.width, sx);
      out.add((border.right, Rect.fromLTRB(x(right - n), y(top), x(right), y(bottom))));
    }
    return out;
  }

  /// 子元件的繪製要裁在哪裡：有接縫的那幾邊，元件的邊落在像素中間時，裁掉外框往裡取整後多出的那一小條
  /// （不然底色只蓋到半個像素，線的外側多一條發糊的邊；裁掉後露出底下的底色）。其他邊不裁；不必裁時是 null。
  @visibleForTesting
  static Rect? clipRect(Size size, Matrix4 transform, double ratio, Border border) {
    final g = _gridOf(size, transform, ratio);
    if (g == null) return null;
    const slack = 1e-3;
    final left = _visible(border.left) ? g.x(g.left) : Rect.largest.left;
    final top = _visible(border.top) ? g.y(g.top) : Rect.largest.top;
    final right = _visible(border.right) ? g.x(g.right) : Rect.largest.right;
    final bottom = _visible(border.bottom) ? g.y(g.bottom) : Rect.largest.bottom;
    final cut = left > slack || top > slack || right < size.width - slack || bottom < size.height - slack;
    return cut ? Rect.fromLTRB(left, top, right, bottom) : null;
  }
}
