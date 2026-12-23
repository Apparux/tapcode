// 掛勾樣式畫在元件上（主題第五步）。網頁端在核心元件上寫了掛勾的 class（`.button`、`.composer`…），主題的 theme.css 照
// `[data-part="…"]` 選它們（scripts/theme-check/themeCheck.ts 的 PARTS）；App 對應的元件用 [ThemePart] 報上掛勾的名稱、狀態與
// 變化，拿到算好的 [PartStyle]（theme/theme_parts.dart），照它換掉自己原本的底、框、圓角、陰影、字（見 [PartSurface]、
// [PartText]），transform 與 opacity 由 [ThemePart] 自己畫（跟著 transition 的時間過場）。
// - 官方的「默认」與沒有 theme.css 的主題：[PartStyle.none]，元件照原本的畫法，畫面一點都不變；樹的形狀不跟著主題變（換主題時
//   裡面的輸入框、捲動位置都留著）：滑過、按下的偵測與 transform 那一層一直都在，主題沒用到時什麼都不做。
// - 受保護的畫面（批准卡片、CLI 選單的確認、登入、危險操作的確認…，網頁端的 [data-protected]）包 [ThemeProtected]：裡面的
//   掛勾一律照核心的樣子（docs/extensions/security.md 的 S-09）。
// - 外層的掛勾往下傳（子孫、子元素組合子照它比）；Markdown、氣泡裡的標籤由畫它們的元件照 [PartScope.resolve] 算。
// - 指標的狀態：`:hover` 只給滑鼠（Flutter 沒有 iPhone 上 :hover 黏住的行為），`:active` 是手指或滑鼠按著的時候；元件自己記著
//   按下、滑過的（TapButton 的 `_down`）給 [ThemePart.active]、[ThemePart.hover]，沒有的這裡記。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import '../theme/theme_css.dart';
import '../theme/theme_paint.dart';
import '../theme/theme_parts.dart';
import 'css_paint.dart';
import 'theme_surface.dart';
import 'ui_scale.dart';

export '../theme/theme_parts.dart' show PartNode, PartStyle;

/// 主題的掛勾樣式（這一套深淺）；官方的「默认」、沒有 theme.css（或還沒讀到）的主題是 null。
ThemeParts? themePartsOf(ThemeLook? look) {
  final sheet = look?.sheet;
  if (look == null || sheet == null || sheet.rules.isEmpty) return null;
  return _parts[look] ??= ThemeParts(sheet, dark: look.dark, root: look.valueOf);
}

final _parts = Expando<ThemeParts>('ThemeParts');

/// 照這台裝置與現在的畫面算 `@media` 的條件（滑鼠或觸控、減少動態效果、系統的深淺、視窗寬）。
MediaEnv mediaEnvOf(BuildContext context) {
  final touch = UiScale.touchOf(context);
  return MediaEnv(
    hover: !touch,
    finePointer: !touch,
    reducedMotion: MediaQuery.maybeDisableAnimationsOf(context) ?? false,
    systemDark: MediaQuery.maybePlatformBrightnessOf(context) == Brightness.dark,
    width: (MediaQuery.maybeSizeOf(context)?.width ?? 402) * UiScale.scaleOf(context),
  );
}

/// 往下傳外層的掛勾（由外往內）與是不是在受保護的畫面裡。
class PartScope extends InheritedWidget {
  const PartScope._({required this.chain, required this.protected, required super.child});

  final List<PartNode> chain;
  final bool protected;

  static PartScope? _of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<PartScope>();

  /// 外層的掛勾（由外往內）。
  static List<PartNode> chainOf(BuildContext context) => _of(context)?.chain ?? const [];

  /// 在受保護的畫面裡（掛勾樣式不套）。
  static bool protectedOf(BuildContext context) => _of(context)?.protected ?? false;

  /// 在外層的掛勾裡面再算一個元素（Markdown、氣泡裡的標籤：[nodes] 由外往內，最後一個是要算的）。官方的「默认」、受保護的
  /// 畫面、主題沒寫到時是 [PartStyle.none]。
  static PartStyle resolve(BuildContext context, List<PartNode> nodes, {String? pseudoElement}) {
    if (nodes.isEmpty) return PartStyle.none;
    final parts = themePartsOf(TapTheme.of(context).look);
    if (parts == null || protectedOf(context)) return PartStyle.none;
    final chain = [...chainOf(context), ...nodes];
    if (!parts.touchesChain(chain)) return PartStyle.none;
    final env = parts.usesMediaChain(chain) ? mediaEnvOf(context) : const MediaEnv();
    return parts.resolve(chain, env: env, pseudoElement: pseudoElement);
  }

  @override
  bool updateShouldNotify(PartScope old) => old.protected != protected || !_sameChain(old.chain, chain);

  static bool _sameChain(List<PartNode> a, List<PartNode> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (a[index] != b[index]) return false;
    }
    return true;
  }
}

/// 受保護的畫面（網頁端的 [data-protected]）：裡面的掛勾照核心的樣子，主題的 theme.css 碰不到（S-09）。[enabled] 是 false 時
/// 不保護（ContextMenu 只有確認那一層、表單那一層受保護）；樹的形狀不跟著它變。
class ThemeProtected extends StatelessWidget {
  const ThemeProtected({super.key, this.enabled = true, required this.child});

  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) => PartScope._(
    chain: PartScope.chainOf(context),
    protected: enabled || PartScope.protectedOf(context),
    child: child,
  );
}

/// 一個對應掛勾的元件：照主題的 theme.css 算出它的樣子交給 [builder]（主題沒寫到時是 [PartStyle.none]，照原本的畫）。
/// transform 與 opacity 由這裡畫在 [builder] 畫出來的整塊上（跟著 transition 過場）。
class ThemePart extends StatefulWidget {
  const ThemePart({
    super.key,
    required this.part,
    this.states = const {},
    this.variants = const {},
    this.disabled = false,
    this.hover,
    this.active,
    this.focusVisible = false,
    this.effects = true,
    required this.builder,
  });

  /// 掛勾的名稱（docs/extensions/themes.md 的「掛勾」）。
  final String part;

  /// 現在的狀態（`active`、`selected`、`focused`、`blocked`…）。
  final Set<String> states;

  /// 變化（按鈕的 `primary`、`danger`、`danger-fill`、`small`、`large`；一顆按鈕可以有好幾個）。
  final Set<String> variants;

  /// 按不下（`:disabled`）。
  final bool disabled;

  /// 滑鼠在上面（元件自己記的）；null 時這裡記（只有主題的規則看 :hover 時）。
  final bool? hover;

  /// 按著（元件自己記的）；null 時這裡記（只有主題的規則看 :active 時）。
  final bool? active;

  /// 鍵盤焦點的外框正顯示著（`:focus-visible`）。
  final bool focusVisible;

  /// transform、opacity 畫在這一塊上（false：元件自己畫，例如要讓外框跟著縮放的只縮那一塊）。
  final bool effects;

  final Widget Function(BuildContext context, PartStyle style) builder;

  @override
  State<ThemePart> createState() => _ThemePartState();
}

class _ThemePartState extends State<ThemePart> {
  var _hover = false;
  var _active = false;

  void _setHover(bool value) {
    if (value != _hover && mounted) setState(() => _hover = value);
  }

  void _setActive(bool value) {
    if (value != _active && mounted) setState(() => _active = value);
  }

  @override
  Widget build(BuildContext context) {
    final look = TapTheme.of(context).look;
    final parts = themePartsOf(look);
    final scope = PartScope._of(context);
    final protected = scope?.protected ?? false;
    final themed = parts != null && !protected;
    final watch = themed && parts.watchesPointer(widget.part);
    final hover = widget.hover ?? (watch && _hover);
    final active = widget.active ?? (watch && _active);
    final node = PartNode(
      widget.part,
      states: widget.states,
      variants: widget.variants,
      hover: hover,
      active: active,
      focusVisible: widget.focusVisible,
      disabled: widget.disabled,
    );
    final chain = [...?scope?.chain, node];
    var style = PartStyle.none;
    if (themed && parts.touches(widget.part)) {
      final env = parts.usesMedia(widget.part) ? mediaEnvOf(context) : const MediaEnv();
      style = parts.resolve(chain, env: env);
    }
    final trackHover = watch && widget.hover == null;
    final trackActive = watch && widget.active == null;
    // 滑過與按下的偵測一直都在（樹的形狀不變），沒有用到時不接事件。
    // 兩層都用 translucent：整塊範圍都算滑過、按住（跟 CSS 的盒子一樣），命中的結果照裡面的元件回報。
    // 不能用 MouseRegion 的 opaque: false：它的 hitTest 一律回 false，外層的 TapRegion、GestureDetector
    // 就以為沒點到（小框裡點選項會被當成點在小框外面而收起）。
    return MouseRegion(
      hitTestBehavior: HitTestBehavior.translucent,
      onEnter: trackHover ? (_) => _setHover(true) : null,
      onExit: trackHover ? (_) => _setHover(false) : null,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: trackActive ? (_) => _setActive(true) : null,
        onPointerUp: trackActive ? (_) => _setActive(false) : null,
        onPointerCancel: trackActive ? (_) => _setActive(false) : null,
        child: PartScope._(
          chain: chain,
          protected: protected,
          // builder 拿到的 context 在這一層的 PartScope 底下：裡面再算的標籤（Markdown 的 a、code）接在這個掛勾後面。
          child: PartEffects(
            style: widget.effects ? style : PartStyle.none,
            child: Builder(builder: (context) => widget.builder(context, style)),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------------------------------------------
// transform 與 opacity

/// 把主題的 transform（translate、scale，以中心為準）與 opacity 畫在 [child] 上，跟著 transition 的時間過場（系統要求減少
/// 動態效果時直接換）。沒有時（官方的「默认」）什麼都不做：不多一層圖層，畫面不變。
class PartEffects extends StatefulWidget {
  const PartEffects({super.key, required this.style, required this.child});

  final PartStyle style;
  final Widget child;

  @override
  State<PartEffects> createState() => _PartEffectsState();
}

typedef _Effect = ({Offset translate, double scaleX, double scaleY, double opacity});

const _still = (translate: Offset.zero, scaleX: 1.0, scaleY: 1.0, opacity: 1.0);

class _PartEffectsState extends State<PartEffects> with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  _Effect _from = _still;
  _Effect _to = _still;
  Curve _curve = Curves.linear;

  _Effect _target(PartStyle style) {
    final transform = style.transform;
    return (
      translate: transform?.translate ?? Offset.zero,
      scaleX: transform?.scaleX ?? 1,
      scaleY: transform?.scaleY ?? 1,
      opacity: style.opacity ?? 1,
    );
  }

  _Effect get _now {
    final controller = _controller;
    if (controller == null || !controller.isAnimating) return _to;
    final t = _curve.transform(controller.value);
    return (
      translate: Offset.lerp(_from.translate, _to.translate, t)!,
      scaleX: _from.scaleX + (_to.scaleX - _from.scaleX) * t,
      scaleY: _from.scaleY + (_to.scaleY - _from.scaleY) * t,
      opacity: _from.opacity + (_to.opacity - _from.opacity) * t,
    );
  }

  @override
  void initState() {
    super.initState();
    _to = _target(widget.style);
  }

  @override
  void didUpdateWidget(PartEffects old) {
    super.didUpdateWidget(old);
    final next = _target(widget.style);
    if (next == _to) return;
    final transition =
        widget.style.transitionOf(
          next.opacity != _to.opacity && next.translate == _to.translate && next.scaleX == _to.scaleX
              ? 'opacity'
              : 'transform',
        ) ??
        old.style.transitionOf('transform');
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (transition == null || reduce) {
      _controller?.stop();
      _from = _to = next;
      return;
    }
    _from = _now;
    _to = next;
    _curve = transition.curve;
    final controller = _controller ??= AnimationController(vsync: this)..addListener(() => setState(() {}));
    controller
      ..duration = transition.duration + transition.delay
      ..forward(from: 0);
    if (transition.delay > Duration.zero) {
      final total = (transition.duration + transition.delay).inMicroseconds;
      _curve = Interval(transition.delay.inMicroseconds / total, 1, curve: transition.curve);
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = _now;
    return _Effects(
      translate: now.translate * (UiScale.touchOf(context) ? 1.0 : desktopPx),
      scaleX: now.scaleX,
      scaleY: now.scaleY,
      opacity: now.opacity,
      child: widget.child,
    );
  }
}

class _Effects extends SingleChildRenderObjectWidget {
  const _Effects({
    required this.translate,
    required this.scaleX,
    required this.scaleY,
    required this.opacity,
    super.child,
  });

  final Offset translate;
  final double scaleX;
  final double scaleY;
  final double opacity;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderEffects(translate: translate, scaleX: scaleX, scaleY: scaleY, opacity: opacity);

  @override
  void updateRenderObject(BuildContext context, _RenderEffects renderObject) {
    renderObject
      ..translate = translate
      ..scaleX = scaleX
      ..scaleY = scaleY
      ..opacity = opacity;
  }
}

class _RenderEffects extends RenderProxyBox {
  _RenderEffects({required this._translate, required this._scaleX, required this._scaleY, required this._opacity});

  Offset _translate;
  set translate(Offset value) {
    if (value == _translate) return;
    _translate = value;
    markNeedsPaint();
  }

  double _scaleX;
  set scaleX(double value) {
    if (value == _scaleX) return;
    _scaleX = value;
    markNeedsPaint();
  }

  double _scaleY;
  set scaleY(double value) {
    if (value == _scaleY) return;
    _scaleY = value;
    markNeedsPaint();
  }

  double _opacity;
  set opacity(double value) {
    if (value == _opacity) return;
    final faded = _opacity < 1;
    _opacity = value;
    if (faded != (value < 1)) markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  bool get _identity => _translate == Offset.zero && _scaleX == 1 && _scaleY == 1;

  @override
  bool get alwaysNeedsCompositing => child != null && _opacity < 1;

  /// CSS 的 transform-origin 預設是中心：以這一塊的中心縮放，再位移。
  Matrix4 get _matrix {
    final center = size.center(Offset.zero);
    return Matrix4.translationValues(_translate.dx + center.dx, _translate.dy + center.dy, 0)
      ..multiply(Matrix4.diagonal3Values(_scaleX, _scaleY, 1))
      ..multiply(Matrix4.translationValues(-center.dx, -center.dy, 0));
  }

  final _opacityLayer = LayerHandle<OpacityLayer>();
  final _transformLayer = LayerHandle<TransformLayer>();

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null) return;
    void paintMoved(PaintingContext context, Offset offset) {
      if (_identity) {
        _transformLayer.layer = null;
        context.paintChild(child!, offset);
        return;
      }
      _transformLayer.layer = context.pushTransform(
        needsCompositing,
        offset,
        _matrix,
        (context, offset) => context.paintChild(child!, offset),
        oldLayer: _transformLayer.layer,
      );
    }

    if (_opacity >= 1) {
      _opacityLayer.layer = null;
      paintMoved(context, offset);
      return;
    }
    _opacityLayer.layer = context.pushOpacity(
      offset,
      (_opacity * 255).round().clamp(0, 255),
      paintMoved,
      oldLayer: _opacityLayer.layer,
    );
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (_identity) return super.hitTest(result, position: position);
    return result.addWithPaintTransform(
      transform: _matrix,
      position: position,
      hitTest: (result, position) => super.hitTest(result, position: position),
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    if (!_identity) transform.multiply(_matrix);
  }

  @override
  void dispose() {
    _opacityLayer.layer = null;
    _transformLayer.layer = null;
    super.dispose();
  }
}

// ---------------------------------------------------------------------------------------------------------------
// 表面：底、框、圓角、陰影

/// 一塊表面套上主題的掛勾樣式：沒寫到的照元件原本的（[color]、[paint]、[border]、[radius]、[shadows]、[inset]）。
/// [scale] 是 CSS 像素換成這裡的倍數（電腦上 desktopPx）；[current] 是這一塊的字色（currentcolor 照它）；[box] 是這一塊的
/// 大小（百分比的圓角照它，沒有時照 [radius] 原本的）。
class PartSurface {
  factory PartSurface(
    PartStyle style, {
    required Color color,
    CssPaint? paint,
    Border? border,
    BorderRadius? radius,
    BoxShape shape = BoxShape.rectangle,
    List<BoxShadow>? shadows,
    List<BoxShadow> inset = const [],
    Color? current,
    double scale = 1,
    Size? box,
    double em = 16,
    Gradient? gradient,
  }) {
    if (style.isEmpty) {
      return PartSurface._(
        color: color,
        paint: paint,
        border: border,
        radius: radius,
        shape: shape,
        shadows: shadows,
        inset: inset,
        themed: false,
        gradient: gradient,
      );
    }
    // 底：background 的簡寫換掉顏色與圖（漸層、主題的圖檔）；只寫 background-color 時圖照原本的。
    var themedColor = color;
    var themedPaint = paint;
    if (style.has('background-color')) {
      themedColor = style.colorOf('background-color', current: current) ?? color;
    }
    if (style.has('background-image')) {
      final image = style['background-image']!.trim();
      if (image.toLowerCase() == 'none') {
        themedPaint = null;
      } else {
        final layers = CssPaint.background(image, dark: style.dark);
        // background-color 畫在所有的圖底下（主題的底一畫就不畫 Decoration 的顏色，要放進同一份）。
        if (layers != null) themedPaint = layers.over(themedColor);
      }
    }
    // 框：每一邊照寫的換掉寬、樣式、顏色。
    var themedBorder = border;
    if (style.hasBorder) {
      BorderSide side(String name, BorderSide original) {
        final found = style.side(name, current: current);
        if (found == null) return original;
        final hidden = found.style == 'none' || found.style == 'hidden';
        final width = hidden ? 0.0 : (found.width != null ? found.width! * scale : original.width);
        final visible = found.style != null ? !hidden : original.style != BorderStyle.none;
        if (!visible || width <= 0) return BorderSide.none;
        return BorderSide(color: found.color ?? original.color, width: width);
      }

      final base = border ?? const Border();
      final top = side('top', base.top);
      final right = side('right', base.right);
      final bottom = side('bottom', base.bottom);
      final left = side('left', base.left);
      themedBorder = Border(top: top, right: right, bottom: bottom, left: left);
    }
    // 圓角：寫了的那幾個角換掉；50% 這類照 [box]。
    var themedRadius = radius;
    var themedShape = shape;
    if (shape == BoxShape.circle && box != null) {
      // 主題寫到的圓形（送出鍵、⚡）照半徑是一半的圓角方塊畫：主題的漸層、inset 的陰影、圓角才畫得出來（CSS 的 50%）。
      themedRadius = BorderRadius.circular(box.shortestSide / 2);
      themedShape = BoxShape.rectangle;
    }
    if (style.hasRadius) {
      themedRadius = style.radiusOver(themedRadius ?? BorderRadius.zero, box: box, em: em, scale: scale);
      themedShape = BoxShape.rectangle;
    }
    var themedShadows = shadows;
    var themedInset = inset;
    final themedLayers = style.shadows;
    if (themedLayers != null) {
      themedShadows = themedLayers.outer.isEmpty ? null : [for (final layer in themedLayers.outer) layer.scale(scale)];
      themedInset = [for (final layer in themedLayers.inset) layer.scale(scale)];
    }
    final background = style.has('background-color') || style.has('background-image');
    return PartSurface._(
      color: themedColor,
      paint: themedPaint,
      border: themedBorder,
      radius: themedRadius,
      shape: themedShape,
      shadows: themedShadows,
      inset: themedInset,
      themed: true,
      gradient: background ? null : gradient,
    );
  }

  const PartSurface._({
    required this.color,
    required this.paint,
    required this.border,
    required this.radius,
    required this.shape,
    required this.shadows,
    required this.inset,
    required this.themed,
    this.gradient,
  });

  /// 元件原本畫的 Flutter 漸層（工作中膠囊的底）：主題寫了 background 時不要（換成主題的底），沒寫時照畫。
  final Gradient? gradient;

  final Color color;
  final CssPaint? paint;
  final Border? border;
  final BorderRadius? radius;
  final BoxShape shape;
  final List<BoxShadow>? shadows;
  final List<BoxShadow> inset;

  /// 主題寫到了這一塊（不然每一項都是元件原本的）。
  final bool themed;

  /// 換一個框、其餘照舊（框改由 ui/pixel_seam.dart 對齊實體像素畫時，這裡換成透明的佔位）。
  PartSurface withBorder(Border? border) => PartSurface._(
    color: color,
    paint: paint,
    border: border,
    radius: radius,
    shape: shape,
    shadows: shadows,
    inset: inset,
    themed: themed,
    gradient: gradient,
  );

  /// 畫成 Decoration（照 ui/theme_surface.dart 的 surfaceDecoration：主題的漸層、圖檔、inset 照 CSS 畫）。圓形（送出鍵這類）
  /// 主題沒改圓角時照舊是圓形。
  Decoration decoration(BuildContext context) {
    if (shape == BoxShape.circle) {
      return BoxDecoration(
        color: color,
        gradient: gradient,
        shape: BoxShape.circle,
        border: border,
        boxShadow: shadows,
      );
    }
    if (gradient != null) {
      // 元件原本的 Flutter 漸層：照 BoxDecoration 畫（主題的 inset 照 CSS 畫在框裡）。
      final box = BoxDecoration(gradient: gradient, border: border, borderRadius: radius, boxShadow: shadows);
      return insetBox(box, inset);
    }
    final mixed = border != null && radius != null && radius != BorderRadius.zero && !_uniform(border!);
    return surfaceDecoration(
      context,
      paint: paint,
      color: color,
      border: mixed ? _singleColor(border!) : border,
      borderRadius: radius,
      boxShadow: shadows,
      inset: inset,
    );
  }

  static bool _uniform(Border border) =>
      border.top == border.right && border.top == border.bottom && border.top == border.left;
}

/// 有圓角時 Flutter 的 Border 只畫得了四邊同一個顏色（各邊的寬可以不同）：顏色不一樣時取最寬那一邊的顏色（主題很少這樣寫；
/// 左邊一條粗線的引用沒有圓角，照各邊畫）。
Border _singleColor(Border border) {
  final sides = [border.top, border.right, border.bottom, border.left].where((side) => side.width > 0).toList();
  if (sides.isEmpty || sides.map((side) => side.color).toSet().length <= 1) return border;
  final main = sides.reduce((a, b) => a.width >= b.width ? a : b).color;
  BorderSide recolor(BorderSide side) => side.width > 0 ? side.copyWith(color: main) : side;
  return Border(
    top: recolor(border.top),
    right: recolor(border.right),
    bottom: recolor(border.bottom),
    left: recolor(border.left),
  );
}

/// 自己畫的一般按鈕（`.button` 的各種：危險操作的確認鍵、外框的小按鈕…；TapButton 自己接）套上主題的掛勾樣式：[box] 是原本的
/// 底、框與圓角，陰影照 --button-shadow（電腦上乘 [scale]）。[builder] 拿到換好的 Decoration、算好的樣子（字用 [PartText]）與
/// 主題換過的字色（圖示跟著字色，網頁端的 svg 是 currentColor）。主題沒寫到時 Decoration 跟原本的一模一樣。
class PartButton extends StatelessWidget {
  const PartButton({
    super.key,
    this.variants = const {},
    this.disabled = false,
    this.active,
    required this.box,
    required this.foreground,
    this.scale = 1,
    required this.builder,
  });

  final Set<String> variants;
  final bool disabled;
  final bool? active;
  final BoxDecoration box;
  final Color foreground;
  final double scale;
  final Widget Function(BuildContext context, Decoration decoration, PartStyle part, Color foreground) builder;

  @override
  Widget build(BuildContext context) {
    final shadows = TapTheme.of(context).shadows;
    return ThemePart(
      part: 'button',
      variants: variants,
      disabled: disabled,
      active: active,
      builder: (context, part) {
        if (part.isEmpty) {
          return builder(
            context,
            box.shadowed(shadows.buttonShadow, shadows.buttonInset, scale: scale),
            part,
            foreground,
          );
        }
        final surface = PartSurface(
          part,
          color: box.color ?? const Color(0x00000000),
          border: box.border is Border ? box.border as Border : null,
          radius: box.borderRadius is BorderRadius ? box.borderRadius as BorderRadius : null,
          shadows: [...?box.boxShadow, ...scaledShadows(shadows.buttonShadow, scale)].orNull,
          inset: scaledShadows(shadows.buttonInset, scale),
          current: foreground,
          scale: scale,
        );
        return builder(context, surface.decoration(context), part, part.textColor(inherited: foreground) ?? foreground);
      },
    );
  }
}

/// 只有圖示的按鈕（`.icon-button`）的那一塊套上主題的掛勾樣式（`[data-part="icon-button"]`）：[color] 是原本的底（沒有是
/// null）、[ink] 是圖示原本的顏色（主題的 color 換掉它，網頁端的 svg 是 currentColor）；滑過、按著照元件自己記的。
class PartIconBox extends StatelessWidget {
  const PartIconBox({
    super.key,
    this.width,
    this.height,
    required this.radius,
    this.color,
    required this.ink,
    this.hover,
    this.active,
    this.disabled = false,
    this.scale = 1,
    this.duration,
    required this.builder,
  });

  final double? width;
  final double? height;
  final BorderRadius radius;
  final Color? color;
  final Color ink;
  final bool? hover;
  final bool? active;
  final bool disabled;
  final double scale;

  /// 底色換的時候過場（原本是 AnimatedContainer 的那幾顆）；null 是直接換。
  final Duration? duration;
  final Widget Function(Color ink) builder;

  @override
  Widget build(BuildContext context) => ThemePart(
    part: 'icon-button',
    hover: hover,
    active: active,
    disabled: disabled,
    builder: (context, part) {
      final decoration = part.isEmpty
          ? BoxDecoration(color: color, borderRadius: radius)
          : PartSurface(
              part,
              color: color ?? const Color(0x00000000),
              radius: radius,
              current: ink,
              scale: scale,
            ).decoration(context);
      final child = builder(part.textColor(inherited: ink) ?? ink);
      final duration = this.duration;
      if (duration != null) {
        return AnimatedContainer(
          duration: duration,
          width: width,
          height: height,
          alignment: Alignment.center,
          decoration: decoration,
          child: child,
        );
      }
      return Container(width: width, height: height, alignment: Alignment.center, decoration: decoration, child: child);
    },
  );
}

/// 主題寫在元件上的毛玻璃（`backdrop-filter`）：只模糊這一塊（照 [radius] 裁），沒寫時什麼都不做（樹的形狀不變）。
Widget partBackdrop(PartStyle style, {required BorderRadius radius, required Widget child}) {
  final value = style['backdrop-filter'];
  final filter = value == null ? null : ThemeBackdrop.parse(value);
  return PanelBackdrop(enabled: filter != null, filter: filter, borderRadius: radius, child: child);
}

// ---------------------------------------------------------------------------------------------------------------
// 字

/// 字套上主題的掛勾樣式（字色、字重、斜體、字距、大小寫、字體、數字的寫法、裝飾線）。
abstract final class PartText {
  /// 換掉 [base] 裡主題寫到的（[inherited] 是 inherit、currentcolor 的字色，沒給時照 [base] 的顏色）。
  static TextStyle style(PartStyle style, TextStyle base, {Color? inherited}) {
    if (style.isEmpty) return base;
    final size = base.fontSize ?? 13;
    var out = base;
    final color = style.textColor(inherited: inherited ?? base.color);
    if (color != null) out = out.copyWith(color: color);
    final weight = style.fontWeight;
    if (weight != null) {
      out = out.copyWith(
        fontWeight: weight,
        fontVariations: base.fontVariations == null ? null : [FontVariation('wght', weight.value.toDouble())],
      );
    }
    final italic = style.italic;
    if (italic != null) out = out.copyWith(fontStyle: italic ? FontStyle.italic : FontStyle.normal);
    final spacing = style.letterSpacing(size);
    if (spacing != null) out = out.copyWith(letterSpacing: spacing);
    final family = style.fontFamily;
    if (family != null) {
      final face = partFace(family, mono: _isMono(base));
      if (face != null) {
        out = out.copyWith(
          fontFamily: face.family,
          fontFamilyFallback: face.fallback,
          fontVariations: face.variable
              ? [FontVariation('wght', (out.fontWeight ?? FontWeight.w400).value.toDouble())]
              : null,
        );
      }
    }
    final numeric = style.numeric;
    if (numeric != null) out = out.copyWith(fontFeatures: [...?base.fontFeatures, ...numeric]);
    final decoration = style.decoration(fontSize: size, current: out.color);
    if (decoration != null) {
      final lines = decoration.lines;
      if (lines != null) {
        out = out.copyWith(
          decoration: TextDecoration.combine([
            if (lines.contains('underline')) TextDecoration.underline,
            if (lines.contains('overline')) TextDecoration.overline,
            if (lines.contains('line-through')) TextDecoration.lineThrough,
          ]),
        );
      }
      if (decoration.hasColor) out = out.copyWith(decorationColor: decoration.color ?? out.color);
      final style = switch (decoration.style) {
        'double' => TextDecorationStyle.double,
        'dotted' => TextDecorationStyle.dotted,
        'dashed' => TextDecorationStyle.dashed,
        'wavy' => TextDecorationStyle.wavy,
        'solid' => TextDecorationStyle.solid,
        _ => null,
      };
      if (style != null) out = out.copyWith(decorationStyle: style);
      // Flutter 的粗細是字型預設粗細的倍數：照字級的 1/14 估字型預設的粗細（多數無襯線字型約 0.07em）。
      final thickness = decoration.thickness;
      if (thickness != null) out = out.copyWith(decorationThickness: thickness / math.max(1, size / 14));
    }
    return out;
  }

  /// 照主題的大小寫換掉 [text]（無障礙的名稱照原本的字，網頁端的 text-transform 不改 DOM 裡的字）。
  static String text(PartStyle style, String text) => style.textCase?.apply(text) ?? text;

  static bool _isMono(TextStyle style) {
    final family = style.fontFamily;
    return family != null &&
        (family == TapText.code.family || TapFaces.bundled.values.any((face) => face.mono && face.family == family));
  }
}

/// 主題寫的底線（`text-decoration-line: underline` 加上粗細、跟字的距離，網頁端照 CSS 畫，Flutter 的字型底線只能換顏色與
/// 粗細的倍數）：照 [text] 與 [textStyle] 一行一行量，從基線往下 [PartStyle.decoration] 的 offset（auto 是字級的 1/14）畫一條
/// 那麼粗的線，顏色是 text-decoration-color（沒寫是字色）。主題沒寫底線時什麼都不畫（樹的形狀不變）。
class PartUnderline extends StatelessWidget {
  const PartUnderline({
    super.key,
    required this.style,
    required this.text,
    required this.textStyle,
    this.textAlign,
    required this.child,
  });

  final PartStyle style;
  final String text;
  final TextStyle textStyle;
  final TextAlign? textAlign;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final size = textStyle.fontSize ?? 14;
    final line = style.decoration(fontSize: size, current: textStyle.color);
    final on = line != null && (line.lines?.contains('underline') ?? false);
    return CustomPaint(
      foregroundPainter: on
          ? _UnderlinePainter(
              text: text,
              style: textStyle,
              align: textAlign ?? TextAlign.start,
              direction: Directionality.maybeOf(context) ?? TextDirection.ltr,
              scaler: MediaQuery.maybeTextScalerOf(context) ?? TextScaler.noScaling,
              color: line.color ?? textStyle.color ?? const Color(0xff000000),
              thickness: line.thickness ?? math.max(1, size / 14),
              offset: line.offset ?? math.max(1, size / 14),
              pixelRatio: MediaQuery.maybeDevicePixelRatioOf(context) ?? 1,
            )
          : null,
      child: child,
    );
  }
}

class _UnderlinePainter extends CustomPainter {
  _UnderlinePainter({
    required this.text,
    required this.style,
    required this.align,
    required this.direction,
    required this.scaler,
    required this.color,
    required this.thickness,
    required this.offset,
    required this.pixelRatio,
  });

  final String text;
  final TextStyle style;
  final TextAlign align;
  final TextDirection direction;
  final TextScaler scaler;
  final Color color;
  final double thickness;
  final double offset;

  /// 裝置像素：線的上緣與粗細對齊整像素（Chrome 把裝飾線畫在整像素上）。
  final double pixelRatio;

  double _snap(double value) => (value * pixelRatio).roundToDouble() / pixelRatio;

  @override
  void paint(Canvas canvas, Size size) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textAlign: align,
      textDirection: direction,
      textScaler: scaler,
    )..layout(maxWidth: size.width);
    final paint = Paint()..color = color;
    for (final line in painter.computeLineMetrics()) {
      // 行尾的空白不畫底線。
      if (line.width <= 0) continue;
      final top = _snap(line.baseline + offset);
      canvas.drawRect(Rect.fromLTWH(line.left, top, line.width, math.max(1 / pixelRatio, _snap(thickness))), paint);
    }
    painter.dispose();
  }

  @override
  bool shouldRepaint(_UnderlinePainter old) =>
      old.text != text ||
      old.style != style ||
      old.align != align ||
      old.color != color ||
      old.thickness != thickness ||
      old.offset != offset ||
      old.scaler != scaler ||
      old.pixelRatio != pixelRatio;
}

/// theme.css 寫的字體清單（`font-family`）換成 App 畫得出來的字體：交給第四步的 [TapText.themeFace]（theme/theme_fonts.dart 的
/// themeFaceOf：照清單的順序接主題宣告而且載好的字體、原生版的系統字、中文字體的名稱與通用字體；[mono] 是等寬的位置）。用到的
/// 主題字體還在載入、或一個都接不上時是 null，照元件原本的字畫；載好時 TapFontScope 讓整棵樹重建一次，這裡再算就換上了。
TapFace? partFace(String families, {bool mono = false}) => TapText.themeFace(families, mono: mono);
