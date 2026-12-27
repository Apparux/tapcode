// 電腦版的外框：一條 1px 的輪廓線圍出「會話欄裡正在看的那一列＋目前的標籤＋正文頁」，三處是同一塊頁面、同一個底色；
// 會話欄與標籤列是外面的底。換會話時兩處突出沿著線滑到新的位置，捲動與調整寬度時跟著內容走。
//
// - 誰是「那一列」「那個標籤」由各自的元件以 [NotchAnchor] 標記；頁面本身以 [NotchPage] 報上底色與標籤列的高。外框不必知道
//   會話欄與標籤列怎麼排。
// - 為什麼用自己的合成層（[_NotchLayer]）：清單捲動、上面多出一列時，那一列自己不重畫，只換父層的位移；在繪製階段讀位置
//   會慢一格，看得到線跟列錯開。合成層在這一格的版面與繪製都結束之後才算位置，畫出來的線與列永遠是同一格的。
// - 主題自己畫會話欄或標籤列的（毛玻璃、液態玻璃、漸層、圖檔）不套用：[notchToneOf] 是 null，各處照原本的畫法。
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'css_paint.dart' show CssPaint;
import 'theme_part.dart';
import 'theme_surface.dart' show SurfaceBox;
import 'ui_scale.dart';

/// 外框的三個顏色：外面的底（會話欄與標籤列）、頁面、輪廓線。
typedef NotchTone = ({Color chrome, Color page, Color line});

/// 突出的兩處：會話欄（或收起的那一排）裡的一列、標籤列裡的一個標籤。
enum NotchSlot { row, tab }

/// 這個主題要不要用一條線圍出頁面；不用時是 null。
NotchTone? notchToneOf(BuildContext context) {
  final c = TapTheme.colorsOf(context);
  final paints = ThemePaints.of(context);
  if (paints.sidebar != null || paints.session != null) return null;
  if (c.sidebarBg.a < 1 || c.sessionBg.a < 1) return null;
  for (final part in const ['sidebar', 'tabbar', 'topbar']) {
    if (!PartScope.resolve(context, [PartNode(part)]).isEmpty) return null;
  }
  return (chrome: notchChrome(c.sidebarBg, c.sessionBg), page: c.sessionBg, line: c.borderStrong);
}

/// 外面的底色：照主題的會話欄底色；跟頁面太接近時往遠離頁面的方向再推一些，淺色至少差 4.2%、深色至少差 3%（標籤與那一列
/// 沒有自己的框，靠這個差別看出是跟頁面同一塊）。
Color notchChrome(Color side, Color page) {
  double level(Color color) => (color.r + color.g + color.b) / 3;
  final s = level(side), p = level(page);
  final need = p > 0.5 ? 0.042 : 0.03;
  if ((s - p).abs() >= need) return side;
  // 頁面是全黑（或全白）時只能往另一邊推。
  final darker = s <= p ? p >= need : p > 1 - need;
  final goal = darker ? p - need : p + need;
  final end = darker ? 0.0 : 1.0;
  final share = s == end ? 1.0 : ((goal - s) / (end - s)).clamp(0.0, 1.0);
  return Color.lerp(side, darker ? const Color(0xff000000) : const Color(0xffffffff), share)!;
}

/// 會話欄裡用的顏色：狀態點外圈、數字的底這些照會話欄底色畫的，跟著換成外面的底色。同一份顏色拿到同一份（不通知底下重畫）。
TapColors notchColors(TapColors c, NotchTone? tone) {
  if (tone == null || c.sidebarBg == tone.chrome) return c;
  final kept = _grounded[c];
  if (kept != null && kept.sidebarBg == tone.chrome) return kept;
  return _grounded[c] = c.copyWith(sidebarBg: tone.chrome);
}

final _grounded = Expando<TapColors>('notchColors');

/// 往下傳外框：[tone] 是 null 時不用外框，各處照原本的畫法。
class NotchScope extends InheritedWidget {
  const NotchScope({super.key, required this.controller, required this.tone, required super.child});

  final NotchController controller;
  final NotchTone? tone;

  static NotchScope? _of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<NotchScope>();

  /// 用外框時的顏色；不用時（手機、主題自己畫的、獨立的測試畫面）是 null。
  static NotchTone? of(BuildContext context) => _of(context)?.tone;

  @override
  bool updateShouldNotify(NotchScope old) => old.controller != controller || old.tone != tone;
}

/// 收著目前標記的列、標籤與頁面（外框每一格讀它們的位置）。
class NotchController {
  final _anchors = <RenderNotchAnchor>[];
  final _pages = <_NotchPageState>[];

  ({Color color, double bar})? get _page {
    for (final page in _pages.reversed) {
      if (page._shown) return (color: page.widget.color, bar: page.widget.bar);
    }
    return null;
  }
}

/// 正文這一頁的底：照 [paint]、[color] 鋪（同 [SurfaceBox]）。用外框時底由外框畫，這裡是透明的，只報上 [bar]（標籤列的高，
/// 0 是沒有標籤列）與底色。藏起來的會話（TickerMode 停著的）不算。
class NotchPage extends StatefulWidget {
  const NotchPage({super.key, required this.bar, this.paint, required this.color, required this.child});

  final double bar;
  final CssPaint? paint;
  final Color color;
  final Widget child;

  @override
  State<NotchPage> createState() => _NotchPageState();
}

class _NotchPageState extends State<NotchPage> {
  NotchController? _controller;
  var _shown = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _shown = TickerMode.valuesOf(context).enabled;
    final next = NotchScope._of(context)?.controller;
    if (next == _controller) return;
    _controller?._pages.remove(this);
    _controller = next?.._pages.add(this);
  }

  @override
  void dispose() {
    _controller?._pages.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 換主題時樹的形狀不變：頁面的狀態（捲動位置、輸入到一半的字）都留著。
    final framed = NotchScope.of(context) != null;
    return SurfaceBox(
      paint: framed ? null : widget.paint,
      color: framed ? const Color(0x00000000) : widget.color,
      child: widget.child,
    );
  }
}

/// 標出這一塊就是突出的那一處（[active] 時）；不影響版面與繪製。
class NotchAnchor extends SingleChildRenderObjectWidget {
  const NotchAnchor({super.key, required this.slot, required this.active, super.child});

  final NotchSlot slot;
  final bool active;

  @override
  RenderNotchAnchor createRenderObject(BuildContext context) =>
      RenderNotchAnchor(NotchScope._of(context)?.controller, slot, active);

  @override
  void updateRenderObject(BuildContext context, RenderNotchAnchor renderObject) => renderObject
    ..controller = NotchScope._of(context)?.controller
    ..slot = slot
    ..active = active;
}

class RenderNotchAnchor extends RenderProxyBox {
  RenderNotchAnchor(this._controller, this.slot, this._active);

  NotchSlot slot;

  NotchController? _controller;
  set controller(NotchController? value) {
    if (value == _controller) return;
    _controller?._anchors.remove(this);
    _controller = value;
    _enlist();
  }

  bool _active;
  set active(bool value) {
    if (value == _active) return;
    _active = value;
    _enlist();
  }

  void _enlist() {
    final list = _controller?._anchors;
    if (list == null) return;
    if (_active && attached) {
      if (!list.contains(this)) list.add(this);
    } else {
      list.remove(this);
    }
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _enlist();
  }

  @override
  void detach() {
    _controller?._anchors.remove(this);
    super.detach();
  }
}

/// 一處突出：沿著線的一段（[start]–[end]）與突出多深。
@immutable
class NotchLip {
  const NotchLip(this.start, this.end, this.depth);

  final double start;
  final double end;
  final double depth;

  NotchLip get flat => NotchLip(start, end, 0);

  static NotchLip? lerp(NotchLip? from, NotchLip? to, double t) {
    if (from == null && to == null) return null;
    final a = from ?? to!.flat;
    final b = to ?? from!.flat;
    return NotchLip(
      ui.lerpDouble(a.start, b.start, t)!,
      ui.lerpDouble(a.end, b.end, t)!,
      ui.lerpDouble(a.depth, b.depth, t)!,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is NotchLip && other.start == start && other.end == end && other.depth == depth;

  @override
  int get hashCode => Object.hash(start, end, depth);
}

/// 頁面的輪廓：左緣在 [x]、上緣在 [y]（沒有標籤列時 [y] 是負的，畫在視窗外），右緣與下緣貼著視窗。[row] 沿著左緣突出、
/// [tab] 沿著上緣突出。外圓角 9、內圓角 8（[unit] 是網頁端的 1 個 CSS 像素）；突出很淺或很短時圓角跟著縮小。
Path notchPath({
  required Size size,
  required double x,
  required double y,
  NotchLip? row,
  NotchLip? tab,
  double unit = 1,
}) {
  const outer = 9.0, inner = 8.0;
  final right = size.width + 16 * unit;
  final bottom = size.height + 16 * unit;
  final path = Path();
  final corner = notchCorner(x: x, y: y, tab: tab, unit: unit);
  void arc(double radius, double toX, double toY, {required bool out}) {
    if (radius <= 0) {
      path.lineTo(toX, toY);
    } else {
      path.arcToPoint(Offset(toX, toY), radius: Radius.circular(radius), clockwise: out);
    }
  }

  path.moveTo(x + corner, y);
  if (tab != null && tab.depth > 1.5 * unit && tab.end - tab.start > 4 * unit) {
    final foot = math.min(inner * unit, tab.depth / 2);
    final head = math.min(math.min(outer * unit, tab.depth / 2), (tab.end - tab.start) / 2);
    final top = y - tab.depth;
    path.lineTo(math.max(x + corner, tab.start - foot), y);
    arc(foot, tab.start, y - foot, out: false);
    path.lineTo(tab.start, top + head);
    arc(head, tab.start + head, top, out: true);
    path.lineTo(tab.end - head, top);
    arc(head, tab.end, top + head, out: true);
    path.lineTo(tab.end, y - foot);
    arc(foot, tab.end + foot, y, out: false);
  }
  path
    ..lineTo(right, y)
    ..lineTo(right, bottom)
    ..lineTo(x, bottom);
  if (row != null && row.depth > 1.5 * unit && row.end - row.start > 4 * unit) {
    final foot = math.min(inner * unit, row.depth / 2);
    final head = math.min(math.min(outer * unit, row.depth / 2), (row.end - row.start) / 2);
    final left = x - row.depth;
    path.lineTo(x, math.min(bottom, row.end + foot));
    arc(foot, x - foot, row.end, out: false);
    path.lineTo(left + head, row.end);
    arc(head, left, row.end - head, out: true);
    path.lineTo(left, row.start + head);
    arc(head, left + head, row.start, out: true);
    path.lineTo(x - foot, row.start);
    arc(foot, x, math.max(y + corner, row.start - foot), out: false);
  }
  path.lineTo(x, y + corner);
  arc(corner, x + corner, y, out: true);
  return path..close();
}

/// 頁面左上角的圓角：第一個標籤離得很近時縮小，兩段圓弧不重疊。
double notchCorner({required double x, required double y, NotchLip? tab, double unit = 1}) {
  if (y < 0) return 0;
  if (tab == null || tab.depth <= 1.5 * unit) return 9 * unit;
  final foot = math.min(8 * unit, tab.depth / 2);
  return (tab.start - foot - x).clamp(0.0, 9 * unit);
}

/// 外框：[side] 是會話欄（或收起的那一排）的寬，頁面的左緣在它的最後 1px；[active] 換了（換會話、換團隊、打開新会话頁）時
/// 兩處突出滑到新的位置。[lifted] 是頁面離開了（標籤頁總覽打開，頁面縮進它的那張卡片）：線與頁面的底淡出，整個視窗是同一片
/// 外面的底，收起總覽時頁面回到原位才淡入。[tone] 是 null 時只畫 [child]。
class NotchFrame extends StatefulWidget {
  const NotchFrame({
    super.key,
    required this.tone,
    required this.side,
    required this.active,
    this.lifted = false,
    required this.child,
  });

  final NotchTone? tone;
  final double side;
  final Object? active;
  final bool lifted;
  final Widget child;

  @override
  State<NotchFrame> createState() => _NotchFrameState();
}

class _NotchFrameState extends State<NotchFrame> with TickerProviderStateMixin {
  final _controller = NotchController();
  final _key = GlobalKey();
  late final _slide = AnimationController(vsync: this, duration: const Duration(milliseconds: 240), value: 1);

  /// 線與頁面的底露出多少：1 是平常的樣子，0 是整個收起來。
  late final _seen = AnimationController(vsync: this, value: widget.lifted ? 0 : 1);

  @override
  void didUpdateWidget(NotchFrame old) {
    super.didUpdateWidget(old);
    if (old.lifted != widget.lifted) {
      final goal = widget.lifted ? 0.0 : 1.0;
      if (widget.tone == null || (MediaQuery.maybeDisableAnimationsOf(context) ?? false)) {
        _seen.value = goal;
      } else {
        // 收起總覽時頁面 240ms 回到原位：前一半還在縮放，後一半才淡入，線不會畫在還沒到位的內容上。
        _seen.animateTo(
          goal,
          duration: Duration(milliseconds: widget.lifted ? 120 : 260),
          curve: widget.lifted ? Curves.easeOut : const Interval(0.45, 1, curve: Curves.easeOut),
        );
      }
    }
    if (old.active == widget.active || widget.tone == null) return;
    (_key.currentContext?.findRenderObject() as RenderNotchFrame?)?.hold();
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _slide.value = 1;
    } else {
      _slide.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _slide.dispose();
    _seen.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => NotchScope(
    controller: _controller,
    tone: widget.tone,
    child: _NotchBox(
      key: _key,
      controller: _controller,
      tone: widget.tone,
      side: widget.side,
      slide: _slide,
      seen: _seen,
      lifted: widget.lifted,
      unit: UiScale.touchOf(context) ? 1.0 : desktopPx,
      child: widget.child,
    ),
  );
}

class _NotchBox extends SingleChildRenderObjectWidget {
  const _NotchBox({
    super.key,
    required this.controller,
    required this.tone,
    required this.side,
    required this.slide,
    required this.seen,
    required this.lifted,
    required this.unit,
    super.child,
  });

  final NotchController controller;
  final NotchTone? tone;
  final double side;
  final Animation<double> slide;
  final Animation<double> seen;
  final bool lifted;
  final double unit;

  static double _ratioOf(BuildContext context) {
    MediaQuery.maybeDevicePixelRatioOf(context);
    return View.maybeOf(context)?.devicePixelRatio ?? 1;
  }

  @override
  RenderNotchFrame createRenderObject(BuildContext context) =>
      RenderNotchFrame(controller: controller, slide: slide, seen: seen)
        ..tone = tone
        ..lifted = lifted
        ..side = side
        ..unit = unit
        ..ratio = _ratioOf(context);

  @override
  void updateRenderObject(BuildContext context, RenderNotchFrame renderObject) => renderObject
    ..tone = tone
    ..lifted = lifted
    ..side = side
    ..unit = unit
    ..ratio = _ratioOf(context);
}

typedef _Shape = ({
  double x,
  double y,
  double line,
  NotchLip? row,
  NotchLip? tab,
  Rect? echo,
  Color page,
  Size size,
  double seen,
});

class RenderNotchFrame extends RenderProxyBox {
  RenderNotchFrame({required this.controller, required this.slide, required this.seen});

  final NotchController controller;
  final Animation<double> slide;
  final Animation<double> seen;

  /// 頁面離開了（見 [NotchFrame.lifted]）：內容正在縮放，照離開前的形狀淡出。
  bool lifted = false;
  _Shape? _kept;

  NotchTone? _tone;
  set tone(NotchTone? value) {
    if (value == _tone) return;
    final flip = (value == null) != (_tone == null);
    _tone = value;
    if (flip) markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  double _side = 0;
  set side(double value) {
    if (value == _side) return;
    _side = value;
    markNeedsPaint();
  }

  double _unit = 1;
  set unit(double value) {
    if (value == _unit) return;
    _unit = value;
    markNeedsPaint();
  }

  double _ratio = 1;
  set ratio(double value) {
    if (value == _ratio) return;
    _ratio = value;
    markNeedsPaint();
  }

  /// 上一次畫出來的兩處，與換會話那一刻的（滑動的起點）。
  NotchLip? _row, _tab, _fromRow, _fromTab;

  /// 換了會話：從現在畫的位置開始滑。
  void hold() {
    _fromRow = _row;
    _fromTab = _tab;
  }

  @override
  bool get alwaysNeedsCompositing => _tone != null;

  final _under = LayerHandle<_NotchLayer>();
  final _over = LayerHandle<_NotchLayer>();

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    slide.addListener(markNeedsPaint);
    seen.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    slide.removeListener(markNeedsPaint);
    seen.removeListener(markNeedsPaint);
    super.detach();
  }

  @override
  void dispose() {
    _under.layer = null;
    _over.layer = null;
    super.dispose();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_tone == null) {
      _under.layer = null;
      _over.layer = null;
      super.paint(context, offset);
      return;
    }
    final under = _under.layer ??= _NotchLayer(this, over: false);
    final over = _over.layer ??= _NotchLayer(this, over: true);
    context.addLayer(under..offset = offset);
    super.paint(context, offset);
    context.addLayer(over..offset = offset);
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 每一格的形狀：在合成階段算（見檔頭）。

  /// [box] 在外框座標裡的矩形；不在畫面上（清單沒排到、收起來的）是 null。
  Rect? _rectOf(RenderBox box) {
    if (!box.attached || !box.hasSize || box.size.isEmpty) return null;
    final transform = box.getTransformTo(this);
    if (transform.storage[0] == 0 || transform.storage[5] == 0) return null;
    return MatrixUtils.transformRect(transform, Offset.zero & box.size);
  }

  /// 這一處現在該在哪裡：同一個會話列在兩個地方時取最上面看得到的那一列。裁在捲動範圍裡，剩下不到 12 就不突出。
  NotchLip? _lipOf(NotchSlot slot, double x, double y) {
    NotchLip? best;
    for (final anchor in controller._anchors) {
      if (anchor.slot != slot) continue;
      var rect = _rectOf(anchor);
      if (rect == null) continue;
      final depth = slot == NotchSlot.row ? x - rect.left : y - rect.top;
      final viewport = RenderAbstractViewport.maybeOf(anchor);
      if (viewport is RenderBox) {
        final view = _rectOf(viewport as RenderBox);
        if (view == null) continue;
        rect = slot == NotchSlot.row
            ? Rect.fromLTRB(rect.left, math.max(rect.top, view.top), rect.right, math.min(rect.bottom, view.bottom))
            : Rect.fromLTRB(math.max(rect.left, view.left), rect.top, math.min(rect.right, view.right), rect.bottom);
      }
      final (start, end) = slot == NotchSlot.row ? (rect.top, rect.bottom) : (rect.left, rect.right);
      if (depth <= 0 || end - start < 12 * _unit) continue;
      if (best == null || start < best.start) best = NotchLip(start, end, depth);
    }
    return best;
  }

  /// 同一個會話還列在另一處（置頂與資料夾裡各一列）：那一列不突出，只鋪淡淡的頁面底色。
  Rect? _echo(NotchLip? row) {
    if (row == null || slide.value < 1) return null;
    for (final anchor in controller._anchors) {
      if (anchor.slot != NotchSlot.row) continue;
      final rect = _rectOf(anchor);
      if (rect == null || (rect.top < row.end && rect.bottom > row.start)) continue;
      final viewport = RenderAbstractViewport.maybeOf(anchor);
      final view = viewport is RenderBox ? _rectOf(viewport as RenderBox) : null;
      final shown = view == null ? rect : rect.intersect(view);
      if (shown.height > 0) return shown;
    }
    return null;
  }

  _Shape _shape() {
    if (_kept case final kept? when lifted) {
      return (
        x: kept.x,
        y: kept.y,
        line: kept.line,
        row: kept.row,
        tab: kept.tab,
        echo: kept.echo,
        page: kept.page,
        size: size,
        seen: seen.value,
      );
    }
    return _kept = _measure();
  }

  _Shape _measure() {
    final tone = _tone!;
    final page = controller._page;
    final t = slide.value >= 1 ? 1.0 : tapEase.transform(slide.value);
    // 線畫在實體像素的正中間：整個畫面放大 14/13 之後 1 個邏輯像素不是整數個實體像素，不對齊會變淡、發糊。
    final global = getTransformTo(null).storage;
    final sx = global[0] * _ratio, sy = global[5] * _ratio;
    final flat = global[1] == 0 && global[4] == 0 && sx > 0 && sy > 0;
    final thick = flat ? math.max(1, (_unit * sx + 1e-6).floor()) : 1;
    final line = flat ? thick / sx : _unit;
    double snap(double value, double scale, double shift) {
      if (!flat) return value;
      final device = value * scale + shift;
      return ((device - thick / 2).roundToDouble() + thick / 2 - shift) / scale;
    }

    double snapX(double value) => snap(value, sx, global[12] * _ratio);
    double snapY(double value) => snap(value, sy, global[13] * _ratio);
    final bar = page?.bar ?? 0;
    final x = snapX(_side - line / 2);
    final y = bar > 0 ? snapY(bar - line / 2) : -20 * _unit;
    var row = _lipOf(NotchSlot.row, x, y);
    var tab = bar > 0 ? _lipOf(NotchSlot.tab, x, y) : null;
    if (t < 1) {
      row = NotchLip.lerp(_fromRow, row, t);
      tab = NotchLip.lerp(_fromTab, tab, t);
    } else {
      _fromRow = _fromTab = null;
    }
    _row = row;
    _tab = tab;
    // 停住時對齊實體像素；滑動中不對齊（一格一格跳）。
    if (t == 1) {
      if (row != null) row = NotchLip(snapY(row.start), snapY(row.end), x - snapX(x - row.depth));
      if (tab != null) tab = NotchLip(snapX(tab.start), snapX(tab.end), y - snapY(y - tab.depth));
    }
    return (
      x: x,
      y: y,
      line: line,
      row: row,
      tab: tab,
      echo: _echo(row),
      page: page?.color ?? tone.page,
      size: size,
      seen: seen.value,
    );
  }

  /// 測試用：這一格畫的兩處。
  @visibleForTesting
  ({NotchLip? row, NotchLip? tab, Rect? echo, double x, double y, double seen}) get debugShape {
    final shape = _shape();
    return (row: shape.row, tab: shape.tab, echo: shape.echo, x: shape.x, y: shape.y, seen: shape.seen);
  }

  void _drawUnder(Canvas canvas, _Shape shape, NotchTone tone) {
    canvas.drawRect(Offset.zero & shape.size, Paint()..color = tone.chrome);
    if (shape.seen <= 0) return;
    canvas.save();
    canvas.clipRect(Offset.zero & shape.size);
    canvas.drawPath(
      notchPath(size: shape.size, x: shape.x, y: shape.y, row: shape.row, tab: shape.tab, unit: _unit),
      Paint()..color = _faded(shape.page, shape.seen),
    );
    if (shape.echo case final echo?) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(echo, Radius.circular(8 * _unit)),
        Paint()..color = _faded(shape.page, 0.6 * shape.seen),
      );
    }
    canvas.restore();
  }

  static Color _faded(Color color, double seen) => seen >= 1 ? color : color.withValues(alpha: color.a * seen);

  void _drawOver(Canvas canvas, _Shape shape, NotchTone tone) {
    if (shape.seen <= 0) return;
    canvas.save();
    canvas.clipRect(Offset.zero & shape.size);
    // 頁面的左上角是圓的：頁面裡鋪滿的東西（右側欄、團隊頁的頂欄）蓋到角上時，補回外面的底色。
    final corner = notchCorner(x: shape.x, y: shape.y, tab: shape.tab, unit: _unit);
    if (corner > 0) {
      canvas.drawPath(
        Path()
          ..moveTo(shape.x, shape.y)
          ..lineTo(shape.x + corner, shape.y)
          ..arcToPoint(Offset(shape.x, shape.y + corner), radius: Radius.circular(corner), clockwise: false)
          ..close(),
        Paint()..color = _faded(tone.chrome, shape.seen),
      );
    }
    canvas.drawPath(
      notchPath(size: shape.size, x: shape.x, y: shape.y, row: shape.row, tab: shape.tab, unit: _unit),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = shape.line
        ..color = _faded(tone.line, shape.seen),
    );
    canvas.restore();
  }
}

/// 外框的一層：頁面底下的底（[over] 是 false）與蓋在最上面的線。每一格合成時重新算形狀，跟上一格一樣就沿用那張圖。
class _NotchLayer extends Layer {
  _NotchLayer(this.frame, {required this.over});

  final RenderNotchFrame frame;
  final bool over;
  Offset offset = Offset.zero;
  ui.Picture? _picture;
  (_Shape, NotchTone, double)? _drawn;

  @override
  bool get alwaysNeedsAddToScene => true;

  @override
  void addToScene(ui.SceneBuilder builder) {
    final tone = frame._tone;
    if (tone == null || !frame.attached || !frame.hasSize) return;
    final key = (frame._shape(), tone, frame._unit);
    if (_picture == null || key != _drawn) {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      over ? frame._drawOver(canvas, key.$1, tone) : frame._drawUnder(canvas, key.$1, tone);
      _picture?.dispose();
      _picture = recorder.endRecording();
      _drawn = key;
    }
    builder.addPicture(offset, _picture!);
  }

  @override
  bool findAnnotations<S extends Object>(AnnotationResult<S> result, Offset localPosition, {required bool onlyFirst}) =>
      false;

  @override
  void dispose() {
    _picture?.dispose();
    _picture = null;
    super.dispose();
  }
}
