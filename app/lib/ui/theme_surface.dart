// 主題包的表面畫在哪（網頁端 styles.css 的元素各寫了哪一個 paint 型別的變數，主題第三步；解法見 theme/theme_paint.dart）：
// - 整個介面最底層（html、body 的 --app-bg）：[ThemeCanvas]，lib/main.dart 把它包在所有畫面底下（TapThemeScope 裡面）。
// - 會話區（`.main`、`.session`、`.chat` 的 --session-bg）、會話欄（`.sidebar`、`.sidebar-rail` 的 --sidebar-bg）、面板
//   （`dialog.sheet`、`.context-menu`、`.option-menu`、`.status-pop`、`.share-menu`、`.turn-*`、`.info-tip-text` 的
//   --panel-bg）、輸入卡（`.composer` 的 --composer-bg）、一般按鈕按著（--button-hover-bg）：[surfaceDecoration] 換掉原本的
//   BoxDecoration（要照 CSS 畫時用第二步的 InsetDecoration，陰影只有一套畫法）。
// - 面板後面的毛玻璃（--panel-backdrop）：[PanelBackdrop]。
// - 輸入卡聚焦時沿著邊框的一圈（`.composer::after` 的 --composer-ring）：[ComposerRing]。
// - 問候的漸層字（`.draft-hello` 的 --greeting-paint）：[GreetingText]。
// 官方的「默认」與沒寫這些的主題照原本的畫法：surfaceDecoration 照舊是同一個 BoxDecoration，其他幾個什麼都不多畫（樹的形狀
// 不跟著主題變：換主題時裡面的輸入框、捲動位置都留著）。
// 效能：毛玻璃只在主題寫了 --panel-backdrop 時才有（官方的「默认」沒有），只模糊面板那一塊；整個介面的底與會話區的底不模糊
// （網頁端也只有暫時浮起來的面板用真的毛玻璃）。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../state/theme_images.dart';
import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'css_paint.dart';
import 'keyboard_bar.dart' show KeyboardLift, appInputFocused;
import 'theme_part.dart';
import 'ui_scale.dart';

/// 網頁端畫布的底色（html 的 --app-bg 不透明時看不到）：瀏覽器照 color-scheme 給，浅色白、深色 #121212。
const _canvasLight = Color(0xffffffff);
const _canvasDark = Color(0xff121212);

/// 照主題 [theme] 讀圖檔。
CssImageLookup _images(String theme) =>
    (url) => ThemeImages.shared.lookup(theme, url);

/// 一塊表面的底（[paint] 是 [ThemePaints] 裡那一個變數的漸層、圖檔，沒有是 null；[color] 是第一步解好的顏色，TapColors 裡的那一個
/// 或元件自己混過的；[boxShadow] 是框外的陰影，[inset] 是同一個變數 inset 的那幾層，見 theme/inset_shadow.dart）。官方的
/// 「默认」與主題沒寫漸層、圖檔、inset，底也不透明（或沒有陰影）時照舊是 BoxDecoration（畫面一點都不變）；不然是第二步的
/// InsetDecoration 加上主題的底：框外的陰影只畫在框外（半透明的底下面不透出陰影）、底、inset、框線照 CSS 的順序畫。
Decoration surfaceDecoration(
  BuildContext context, {
  required CssPaint? paint,
  required Color color,
  BoxBorder? border,
  BorderRadius? borderRadius,
  List<BoxShadow>? boxShadow,
  List<BoxShadow> inset = const [],
}) {
  final box = BoxDecoration(color: color, border: border, borderRadius: borderRadius, boxShadow: boxShadow);
  final look = TapTheme.of(context).look;
  if (look == null) return insetBox(box, inset);
  final shadows = boxShadow != null && boxShadow.isNotEmpty;
  if (paint == null && inset.isEmpty && (color.a >= 1 || !shadows)) return box;
  return InsetDecoration(
    box,
    inset,
    paint: paint,
    theme: look.id,
    viewport: MediaQuery.sizeOf(context),
    px: 1 / UiScale.scaleOf(context),
  );
}

/// 一塊沒有框線與陰影的表面（原本的 ColoredBox）：會話區（--session-bg）這類。[paint]、[color] 同 [surfaceDecoration]；
/// [backdrop] 是 true 時後面是面板的毛玻璃（推入的一頁，見 [PanelBackdrop]）。
class SurfaceBox extends StatelessWidget {
  const SurfaceBox({super.key, required this.paint, required this.color, this.backdrop = false, required this.child});

  final CssPaint? paint;
  final Color color;
  final bool backdrop;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final box = DecoratedBox(
      decoration: surfaceDecoration(context, paint: paint, color: color),
      child: child,
    );
    return backdrop ? PanelBackdrop(borderRadius: BorderRadius.zero, child: box) : box;
  }
}

/// 浮起來的面板（原本的 Container）：同 Container，後面加上面板的毛玻璃（[PanelBackdrop]，圓角照 [decoration] 的）。
/// [fade]、[opacity]、[enabled] 同 PanelBackdrop。
class GlassContainer extends StatelessWidget {
  const GlassContainer({
    super.key,
    this.width,
    this.height,
    this.constraints,
    this.padding,
    this.clipBehavior = Clip.none,
    this.decoration,
    this.fade,
    this.opacity,
    this.enabled = true,
    this.child,
  });

  final double? width;
  final double? height;
  final BoxConstraints? constraints;
  final EdgeInsetsGeometry? padding;
  final Clip clipBehavior;
  final Decoration? decoration;
  final Animation<double>? fade;
  final double? opacity;
  final bool enabled;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final radius = switch (decoration) {
      InsetDecoration(:final box) => box.borderRadius?.resolve(Directionality.maybeOf(context)),
      BoxDecoration(:final borderRadius) => borderRadius?.resolve(Directionality.maybeOf(context)),
      _ => null,
    };
    return PanelBackdrop(
      borderRadius: radius ?? BorderRadius.zero,
      fade: fade,
      opacity: opacity,
      enabled: enabled,
      child: Container(
        width: width,
        height: height,
        constraints: constraints,
        padding: padding,
        clipBehavior: clipBehavior,
        decoration: decoration,
        child: child,
      ),
    );
  }
}

/// 整個介面最底層的底（網頁端 html、body 的 --app-bg）：主題包才畫（官方的「默认」各塊自己有底，這裡不畫，畫面不變）。網頁端
/// html 與 body 各畫一次（html 的是畫布，疊在瀏覽器的底色上：浅色白、深色 #121212），不透明時跟畫一次一樣。
class ThemeCanvas extends StatelessWidget {
  const ThemeCanvas({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final look = theme.look;
    return CustomPaint(
      painter: look == null
          ? null
          : _CanvasPainter(
              layers: ThemePaints.forLook(look).app,
              color: theme.colors.appBg,
              dark: theme.dark,
              theme: look.id,
              viewport: MediaQuery.sizeOf(context),
            ),
      child: child,
    );
  }
}

/// 整個介面那一塊（網頁端的 `.app`，掛勾 app）：工作區（會話欄、會話區、新会话頁；登入頁不是）。主題的底畫在工作區所有內容
/// 底下、[ThemeCanvas] 的 --app-bg 上面，照整個視窗的大小鋪（網頁端 .app 是 left 0、right 0、top 0、高 100dvh），不跟著內容
/// 捲動：「视差滚动」最底下的三層山脊固定在視窗底部，對話、會話欄、輸入卡在它前面捲動，透明、半透明的地方看得到它。推入的
/// 一頁、對話框、選單與看圖畫在它上面（網頁端的 #overlays 在 .app 後面）。裡面的掛勾都接在 app 後面（`[data-part="app"] …`）。
/// 官方的「默认」與主題沒寫到時什麼都不畫。
///
/// 手機鍵盤打開時：焦點在 [KeyboardLift] 包著的地方（會話底部的輸入區、終端、
/// 新会话頁的輸入卡）時，主題的底整個往上移一個鍵盤高（含鍵盤上方「收起键盘」那一列），底邊貼著鍵盤上緣；其他欄位（搜尋、
/// 設定頁）不移，留在畫面底部、被鍵盤蓋住。只移主題的底，工作區的內容照舊由各頁自己讓開鍵盤。上移量照鍵盤這一格的高，跟著
/// 鍵盤升起、收起（網頁端會話輸入卡、新会话頁是 iOS 捲動整頁，一樣跟著鍵盤；終端收起時先 160ms 回到底部，App 一樣跟著鍵盤下去）；
/// 焦點離開輸入框（鍵盤即將收起）時照舊，跟著鍵盤下去。鍵盤開著時焦點換到另一區，照網頁端 `.app` 的 `transition: top 160ms
/// ease-out` 滑過去。
class AppSurface extends StatefulWidget {
  const AppSurface({super.key, required this.child});

  final Widget child;

  @override
  State<AppSurface> createState() => _AppSurfaceState();
}

class _AppSurfaceState extends State<AppSurface> with SingleTickerProviderStateMixin {
  /// 照不照鍵盤上移：0 不移、1 移一個鍵盤高，中間是鍵盤開著時換區的過場。
  late final _share = AnimationController(vsync: this, duration: TapMotion.fast, value: KeyboardLift.focused ? 1 : 0)
    ..addListener(_update);

  /// 上次決定的去處（同一個去處不重新起動畫）。
  late var _target = _share.value;

  /// 這一格的鍵盤高（MediaQuery 的 viewInsets，含「收起键盘」那一列；見 ui/keyboard_bar.dart）。
  var _keyboard = 0.0;
  var _reduceMotion = false;

  /// 主題的底往上移多少（改變時只重畫底，工作區不重建）。
  final _lift = ValueNotifier(0.0);

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_focusChanged);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_focusChanged);
    _share.dispose();
    _lift.dispose();
    super.dispose();
  }

  /// [_KeyboardWatch] 每次 MediaQuery 改變（鍵盤升起、收起的每一格）交來。
  void _sawKeyboard(double keyboard, bool reduceMotion) {
    _keyboard = keyboard;
    _reduceMotion = reduceMotion;
    // 鍵盤已收起：照現在的焦點重新決定（收起的途中照舊跟著鍵盤下去）。
    if (keyboard == 0) _go(KeyboardLift.focused ? 1 : 0, animate: false);
    _update();
  }

  void _focusChanged() {
    // 焦點換進 KeyboardLift：移；換到 App 自己的其他輸入框：不移。焦點離開輸入框（鍵盤即將收起）、換進網頁框裡的輸入框：照舊。
    if (KeyboardLift.focused) {
      _go(1, animate: true);
    } else if (appInputFocused) {
      _go(0, animate: true);
    }
  }

  void _go(double target, {required bool animate}) {
    if (target == _target && (animate || !_share.isAnimating)) return;
    _target = target;
    if (!animate || _keyboard == 0 || _reduceMotion) {
      _share.value = target;
    } else {
      _share.animateTo(target, curve: Curves.easeOut);
    }
  }

  void _update() => _lift.value = _share.value * _keyboard;

  @override
  Widget build(BuildContext context) => ThemePart(
    part: 'app',
    builder: (context, style) => DecoratedBox(
      decoration: style.isEmpty
          ? const BoxDecoration()
          : _LiftedDecoration(
              PartSurface(
                style,
                color: const Color(0x00000000),
                scale: UiScale.touchOf(context) ? 1.0 : desktopPx,
              ).decoration(context),
              _lift,
            ),
      child: _KeyboardWatch(onKeyboard: _sawKeyboard, child: widget.child),
    ),
  );
}

/// 讀鍵盤這一格的高交給 [AppSurface]：只有這一層跟著 MediaQuery 重建（[child] 是同一個，工作區不重建）。
class _KeyboardWatch extends StatelessWidget {
  const _KeyboardWatch({required this.onKeyboard, required this.child});

  final void Function(double keyboard, bool reduceMotion) onKeyboard;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    onKeyboard(MediaQuery.viewInsetsOf(context).bottom, MediaQuery.maybeDisableAnimationsOf(context) ?? false);
    return child;
  }
}

/// 往上移 [lift] 畫 [inner]（掛勾 app 的底跟著鍵盤上移；上移後底下露出的是 [ThemeCanvas]）。命中照 [inner]，跟原本一樣是
/// 整塊。[lift] 改變時只重畫這一層。
class _LiftedDecoration extends Decoration {
  const _LiftedDecoration(this.inner, this.lift);

  final Decoration inner;
  final ValueNotifier<double> lift;

  @override
  bool get isComplex => inner.isComplex;

  @override
  bool hitTest(Size size, Offset position, {TextDirection? textDirection}) =>
      inner.hitTest(size, position, textDirection: textDirection);

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) =>
      _LiftedPainter(onChanged == null ? inner.createBoxPainter() : inner.createBoxPainter(onChanged), lift, onChanged);

  @override
  bool operator ==(Object other) => other is _LiftedDecoration && other.inner == inner && identical(other.lift, lift);

  @override
  int get hashCode => Object.hash(inner, identityHashCode(lift));
}

class _LiftedPainter extends BoxPainter {
  _LiftedPainter(this._inner, this._lift, super.onChanged) {
    if (onChanged case final changed?) _lift.addListener(changed);
  }

  final BoxPainter _inner;
  final ValueNotifier<double> _lift;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) =>
      _inner.paint(canvas, offset.translate(0, -_lift.value), configuration);

  @override
  void dispose() {
    if (onChanged case final changed?) _lift.removeListener(changed);
    _inner.dispose();
    super.dispose();
  }
}

class _CanvasPainter extends CustomPainter {
  _CanvasPainter({
    required this.layers,
    required this.color,
    required this.dark,
    required this.theme,
    required this.viewport,
  }) : super(repaint: layers != null && layers.urls.isNotEmpty ? ThemeImages.shared : null);

  final CssPaint? layers;
  final Color color;
  final bool dark;
  final String theme;
  final Size viewport;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final layers = this.layers;
    final lookup = _images(theme);
    final ready = layers != null && layers.ready(lookup);
    final opaque = ready ? layers.opaque : color.a >= 1;
    if (!opaque) canvas.drawRect(rect, Paint()..color = dark ? _canvasDark : _canvasLight);
    for (var pass = 0; pass < (opaque ? 1 : 2); pass++) {
      if (ready) {
        layers.paint(canvas, rect, viewport, image: lookup);
      } else {
        canvas.drawRect(rect, Paint()..color = color);
      }
    }
  }

  @override
  bool shouldRepaint(_CanvasPainter old) =>
      !identical(old.layers, layers) ||
      old.color != color ||
      old.dark != dark ||
      old.theme != theme ||
      old.viewport != viewport;
}

/// 這一塊畫面裡的面板有沒有毛玻璃（主題寫了 --panel-backdrop）：有的話面板外面原本的淡入（FadeTransition、Opacity）要改成
/// 不淡（`kAlwaysCompleteAnimation`、1），交給 [PanelBackdrop] 在毛玻璃的裡面淡入。
bool panelGlass(BuildContext context) => ThemePaints.of(context).backdrop != null;

/// 同 [panelGlass]，照手上的主題（路由的轉場裡外面不一定有 TapTheme，見 TapTheme.liveOf）。
bool glassOf(TapTheme theme) => theme.look != null && ThemePaints.forLook(theme.look!).backdrop != null;

/// 面板後面的毛玻璃（--panel-backdrop，網頁端 backdrop-filter）：主題寫了才有，只模糊面板那一塊（照 [borderRadius] 裁），
/// 面板本身（底、框線、陰影、內容）畫在上面、不裁。
///
/// 淡入淡出：Flutter 的模糊放在淡入的那一層（OpacityLayer）裡面時讀不到背後的畫面（網頁端是整塊連模糊一起淡入）。所以有毛玻璃
/// 時，面板外面原本的淡入改成不淡（見 [panelGlass]），這裡照 [fade]（動畫）或 [opacity]（每一格重建時給）把模糊從沒有調到
/// 全部、把面板淡入。沒有毛玻璃時（官方的「默认」）這裡什麼都不做，外面的淡入照舊：圖層跟原本一模一樣。[enabled] 是 false 時
/// 不模糊（網頁端那個元素沒寫 backdrop-filter）。樹的形狀不跟著主題變。
class PanelBackdrop extends StatelessWidget {
  const PanelBackdrop({
    super.key,
    required this.borderRadius,
    this.fade,
    this.opacity,
    this.enabled = true,
    this.filter,
    required this.child,
  });

  final BorderRadius borderRadius;
  final Animation<double>? fade;
  final double? opacity;
  final bool enabled;

  /// 用這個濾鏡，不照 --panel-backdrop（主題的掛勾樣式寫在元件上的 backdrop-filter，見 ui/theme_part.dart）。
  final ThemeBackdrop? filter;
  final Widget child;

  @override
  Widget build(BuildContext context) => _Backdrop(
    backdrop: enabled ? (filter ?? ThemePaints.of(context).backdrop) : null,
    borderRadius: borderRadius,
    fade: fade,
    opacity: opacity ?? 1,
    child: child,
  );
}

class _Backdrop extends SingleChildRenderObjectWidget {
  const _Backdrop({required this.backdrop, required this.borderRadius, this.fade, this.opacity = 1, super.child});

  final ThemeBackdrop? backdrop;
  final BorderRadius borderRadius;
  final Animation<double>? fade;
  final double opacity;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderBackdrop(backdrop: backdrop, borderRadius: borderRadius, fade: fade, opacity: opacity);

  @override
  void updateRenderObject(BuildContext context, _RenderBackdrop renderObject) {
    renderObject
      ..backdrop = backdrop
      ..borderRadius = borderRadius
      ..fade = fade
      ..opacity = opacity;
  }
}

class _RenderBackdrop extends RenderProxyBox {
  _RenderBackdrop({this._backdrop, required this._borderRadius, this._fade, this._opacity = 1});

  double _opacity;
  set opacity(double value) {
    if (value == _opacity) return;
    _opacity = value;
    if (_backdrop != null) markNeedsPaint();
  }

  ThemeBackdrop? _backdrop;
  set backdrop(ThemeBackdrop? value) {
    if (value == _backdrop) return;
    final had = _backdrop != null;
    _unlisten();
    _backdrop = value;
    _listen();
    if (had != (value != null)) markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  BorderRadius _borderRadius;
  set borderRadius(BorderRadius value) {
    if (value == _borderRadius) return;
    _borderRadius = value;
    if (_backdrop != null) markNeedsPaint();
  }

  Animation<double>? _fade;
  set fade(Animation<double>? value) {
    if (identical(value, _fade)) return;
    _unlisten();
    _fade = value;
    _listen();
    if (_backdrop != null) markNeedsPaint();
  }

  // 只有毛玻璃時才跟著動畫重畫（沒有時淡入由外面的 FadeTransition 處理，這裡不必每一格重畫）。
  var _listening = false;
  void _listen() {
    if (_listening || !attached || _backdrop == null || _fade == null) return;
    _fade!.addListener(markNeedsPaint);
    _listening = true;
  }

  void _unlisten() {
    if (!_listening) return;
    _fade?.removeListener(markNeedsPaint);
    _listening = false;
  }

  @override
  bool get alwaysNeedsCompositing => _backdrop != null;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _listen();
  }

  @override
  void detach() {
    _unlisten();
    super.detach();
  }

  final _layers = BackdropLayers();
  final _fadeLayer = LayerHandle<OpacityLayer>();

  @override
  void paint(PaintingContext context, Offset offset) {
    final backdrop = _backdrop;
    if (backdrop == null || child == null) {
      _layers.clear();
      _fadeLayer.layer = null;
      super.paint(context, offset);
      return;
    }
    final shown = (_fade?.value ?? _opacity).clamp(0.0, 1.0);
    if (shown <= 0) {
      _layers.clear();
      _fadeLayer.layer = null;
      return;
    }
    _layers.paint(context, offset, size, _borderRadius, backdrop, shown);
    if (shown >= 1) {
      _fadeLayer.layer = null;
      super.paint(context, offset);
    } else {
      _fadeLayer.layer = context.pushOpacity(offset, (shown * 255).round(), super.paint, oldLayer: _fadeLayer.layer);
    }
  }

  @override
  void dispose() {
    _layers.clear();
    _fadeLayer.layer = null;
    super.dispose();
  }
}

/// 毛玻璃用的兩層（裁成面板形狀的那一層、讀背後畫面的濾鏡）：自己畫淡入的元件（推 OpacityLayer 的，例如選項選單）在淡入那一層
/// 外面先畫它，面板再畫在上面。
class BackdropLayers {
  final _clip = LayerHandle<ClipRRectLayer>();
  final _filter = LayerHandle<BackdropFilterLayer>();

  /// 在 [offset]、[size] 那一塊（照 [radius] 裁）讀背後已經畫好的畫面，照 [backdrop] 模糊；[strength] 是淡入的進度。
  void paint(
    PaintingContext context,
    Offset offset,
    Size size,
    BorderRadius radius,
    ThemeBackdrop backdrop,
    double strength,
  ) {
    final filter = backdrop.config(strength: strength).resolve(ImageFilterContext(bounds: offset & size));
    // 只模糊面板那一塊：先裁成面板的形狀，在裡面放一層讀背後畫面的濾鏡；面板本身畫在外面（陰影不被裁掉）。
    _clip.layer = context.pushClipRRect(true, offset, Offset.zero & size, radius.toRRect(Offset.zero & size), (
      context,
      offset,
    ) {
      final layer = _filter.layer ??= BackdropFilterLayer();
      layer.filter = filter;
      context.pushLayer(layer, (context, offset) {}, offset);
    }, oldLayer: _clip.layer);
  }

  void clear() {
    _clip.layer = null;
    _filter.layer = null;
  }
}

/// 輸入卡聚焦時沿著邊框的一圈（`.composer::after` 的 --composer-ring：跟邊框一樣 1 寬、蓋在邊框上，聚焦時 400ms 淡入到 0.9、
/// 失焦時淡出；減少動態效果時不做動畫）。主題沒寫（none）時不畫。漸層照整張卡片的大小鋪。
class ComposerRing extends StatefulWidget {
  const ComposerRing({
    super.key,
    required this.focused,
    required this.borderRadius,
    this.width = 1,
    required this.child,
  });

  final bool focused;
  final BorderRadius borderRadius;

  /// 邊框的寬（光圈跟它一樣寬）。
  final double width;
  final Widget child;

  @override
  State<ComposerRing> createState() => _ComposerRingState();
}

class _ComposerRingState extends State<ComposerRing> with SingleTickerProviderStateMixin {
  late final _shown = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 400),
    value: widget.focused ? 1 : 0,
  );

  @override
  void didUpdateWidget(ComposerRing old) {
    super.didUpdateWidget(old);
    if (old.focused == widget.focused) return;
    final target = widget.focused ? 1.0 : 0.0;
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _shown.value = target;
    } else {
      _shown.animateTo(target, curve: tapEase);
    }
  }

  @override
  void dispose() {
    _shown.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ring = ThemePaints.of(context).composerRing;
    final look = TapTheme.of(context).look;
    return CustomPaint(
      foregroundPainter: ring == null || look == null
          ? null
          : _RingPainter(
              ring: ring,
              borderRadius: widget.borderRadius,
              width: widget.width,
              shown: _shown,
              theme: look.id,
              viewport: MediaQuery.sizeOf(context),
            ),
      child: widget.child,
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter({
    required this.ring,
    required this.borderRadius,
    required this.width,
    required this.shown,
    required this.theme,
    required this.viewport,
  }) : super(repaint: ring.urls.isEmpty ? shown : Listenable.merge([shown, ThemeImages.shared]));

  final CssPaint ring;
  final BorderRadius borderRadius;
  final double width;
  final Animation<double> shown;
  final String theme;
  final Size viewport;

  @override
  void paint(Canvas canvas, Size size) {
    final opacity = 0.9 * shown.value;
    final lookup = _images(theme);
    if (opacity <= 0 || !ring.ready(lookup)) return;
    final rect = Offset.zero & size;
    final outer = borderRadius.toRRect(rect);
    // 裡面那一圈照 CSS 的內容框：每個角的半徑少一個邊框寬（不小於 0）。
    Radius inset(Radius corner) => Radius.elliptical(math.max(0, corner.x - width), math.max(0, corner.y - width));
    final inner = RRect.fromRectAndCorners(
      rect.deflate(width),
      topLeft: inset(outer.tlRadius),
      topRight: inset(outer.trRadius),
      bottomLeft: inset(outer.blRadius),
      bottomRight: inset(outer.brRadius),
    );
    canvas.saveLayer(rect, Paint()..color = Color.fromRGBO(0, 0, 0, opacity));
    canvas.clipPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRRect(outer)
        ..addRRect(inner),
    );
    ring.paint(canvas, rect, viewport, image: lookup);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      !identical(old.ring, ring) ||
      old.borderRadius != borderRadius ||
      old.width != width ||
      old.shown != shown ||
      old.theme != theme ||
      old.viewport != viewport;
}

/// 問候（`.draft-hello`）：主題寫了 --greeting-paint 時，漸層照字那一塊的大小鋪、只畫在字上（background-clip: text），字本身照
/// [style] 的顏色（--greeting-fg，主題多半寫 transparent）畫在上面；沒寫時就是原本的字。
class GreetingText extends StatelessWidget {
  const GreetingText(this.text, {super.key, required this.style, this.textAlign});

  final String text;
  final TextStyle style;
  final TextAlign? textAlign;

  // 主題的掛勾樣式（`[data-part="greeting"]`，主題第五步）：字（字體、字重、字距、字色、大小寫）與底線（線、顏色、粗細、跟字的
  // 距離，見 [PartUnderline]）。無障礙的名稱照原本的字。
  @override
  Widget build(BuildContext context) => ThemePart(part: 'greeting', effects: false, builder: _build);

  Widget _build(BuildContext context, PartStyle part) {
    final style = PartText.style(part, this.style).copyWith(decoration: TextDecoration.none);
    final text = PartText.text(part, this.text);
    final plain = PartUnderline(
      style: part,
      text: text,
      textStyle: style,
      textAlign: textAlign,
      child: Text(text, textAlign: textAlign, style: style, semanticsLabel: text == this.text ? null : this.text),
    );
    final paint = ThemePaints.of(context).greeting;
    final look = TapTheme.of(context).look;
    if (paint == null || look == null) return plain;
    return Stack(
      children: [
        // 字的形狀（不透明的字，只當成漸層的遮罩；名稱只念一次）。
        ExcludeSemantics(
          child: _TextFill(
            paint: paint,
            theme: look.id,
            viewport: MediaQuery.sizeOf(context),
            child: Text(
              text,
              textAlign: textAlign,
              style: style.copyWith(color: const Color(0xff000000)),
            ),
          ),
        ),
        plain,
      ],
    );
  }
}

class _TextFill extends SingleChildRenderObjectWidget {
  const _TextFill({required this.paint, required this.theme, required this.viewport, super.child});

  final CssPaint paint;
  final String theme;
  final Size viewport;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderTextFill(paint, theme, viewport);

  @override
  void updateRenderObject(BuildContext context, _RenderTextFill renderObject) {
    renderObject
      ..fill = paint
      ..theme = theme
      ..viewport = viewport;
  }
}

class _RenderTextFill extends RenderProxyBox {
  _RenderTextFill(this._fill, this._theme, this._viewport);

  CssPaint _fill;
  set fill(CssPaint value) {
    if (identical(value, _fill)) return;
    _fill = value;
    markNeedsPaint();
  }

  String _theme;
  set theme(String value) {
    if (value == _theme) return;
    _theme = value;
    markNeedsPaint();
  }

  Size _viewport;
  set viewport(Size value) {
    if (value == _viewport) return;
    _viewport = value;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null) return;
    final canvas = context.canvas;
    // 先畫字的形狀，再只在字上（srcIn）鋪漸層；漸層照這一塊（`.draft-hello` 的框）的大小。
    canvas.saveLayer(null, Paint());
    context.paintChild(child, offset);
    canvas.saveLayer(null, Paint()..blendMode = BlendMode.srcIn);
    _fill.paint(canvas, offset & size, _viewport, image: _images(_theme));
    canvas.restore();
    canvas.restore();
  }
}
