// 截下整個 App 現在的畫面（「标注这个画面…」；網頁端 bridge/src/annotate/marker.ts 的 capture 截整個頁面）：MaterialApp 的
// builder 最外層（UiScale 外面）包一層 [AppShot]，截它就是整個視窗，大小照邏輯像素（跟網頁端的 innerWidth×innerHeight
// 一樣），照裝置的像素比截，最多 2 倍（網頁端 `Math.min(2, devicePixelRatio)`）。
//
// 平台的框（開發伺服器的預覽、右側欄的網頁與 PDF 預覽：iOS、macOS 是 WKWebView，Flutter 網頁版是 iframe）不是 Flutter 畫的，
// 截圖裡沒有它的內容（只有框底下 Flutter 畫的底色）。照圖層樹找出畫了平台框的地方（PlatformViewLayer，照它上面的位移、
// 變換、裁切算出看得到的那一塊；整層透明的、藏起來沒畫的不算），蓋上一塊淡灰底，中間寫「无法截取网页内容」，標注的人與 CLI
// 看得出那裡是網頁、不是畫面壞了。網頁端截圖時跨來源的 iframe 也是空白的。
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'keyboard_bar.dart' show appInputFocused;

/// 蓋在平台的框上面的字。
const appShotHoleText = '无法截取网页内容';

/// 截好的畫面：PNG 與視口（整個視窗的邏輯像素，四捨五入成整數）。
class AppShotImage {
  const AppShotImage({required this.png, required this.width, required this.height});

  final Uint8List png;
  final int width;
  final int height;
}

/// 包住整個 App（MaterialApp 的 builder 最外層）：截圖照它截。同一時間只有一份。
class AppShot extends SingleChildRenderObjectWidget {
  const AppShot({super.key, required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _ShotBoundary._(_registry);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {}

  static final _registry = _Registry();
}

class _Registry {
  _ShotBoundary? current;
}

class _ShotBoundary extends RenderRepaintBoundary {
  _ShotBoundary._(this._registry);

  final _Registry _registry;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _registry.current = this;
  }

  @override
  void detach() {
    if (identical(_registry.current, this)) _registry.current = null;
    super.detach();
  }

  /// 平台的框在截圖裡的範圍（這一層的邏輯像素）：照上次合成時的圖層樹算。
  List<Rect> holes() {
    final root = layer;
    if (root is! ContainerLayer) return const [];
    final found = <Rect>[];
    final bounds = Offset.zero & size;
    // 根那一層自己的位移在截圖時扣掉了（OffsetLayer.toImage），它底下的座標就是這一層的座標。
    for (var child = root.firstChild; child != null; child = child.nextSibling) {
      _visit(child, Matrix4.identity(), bounds, found);
    }
    return found;
  }

  /// [layer] 的座標換到根上是 [toRoot]，看得到的範圍不超出 [clip]（根上的座標）。
  static void _visit(Layer layer, Matrix4 toRoot, Rect clip, List<Rect> found) {
    // 截圖裡不畫的那一層（[AppShotHidden]）：裡面的平台框也不蓋。
    if (layer is _HiddenLayer) return;
    if (layer is PlatformViewLayer) {
      final rect = MatrixUtils.transformRect(toRoot, layer.rect).intersect(clip);
      if (rect.width > 0.5 && rect.height > 0.5) found.add(rect);
      return;
    }
    if (layer is! ContainerLayer) return;
    // 整層透明（淡出到底、藏著）的不算。
    if (layer is OpacityLayer && layer.alpha == 0) return;
    final local = switch (layer) {
      ClipRectLayer(:final clipRect?) => clipRect,
      ClipRRectLayer(:final clipRRect?) => clipRRect.outerRect,
      ClipPathLayer(:final clipPath?) => clipPath.getBounds(),
      _ => null,
    };
    final inner = local == null ? clip : clip.intersect(MatrixUtils.transformRect(toRoot, local));
    if (inner.width <= 0 || inner.height <= 0) return;
    for (var child = layer.firstChild; child != null; child = child.nextSibling) {
      final next = toRoot.clone();
      try {
        layer.applyTransform(child, next);
      } catch (_) {
        // 還沒合成過、算不出位置的那一層（跟著別處的 FollowerLayer 這類）：略過。
        continue;
      }
      _visit(child, next, inner, found);
    }
  }
}

/// 截圖裡不畫的部分（設定的「显示性能监看」那個浮窗）：畫面上照常，截下來的 App 畫面裡沒有它（標注的是 App，不是量測的工具；
/// 網頁端沒有這個浮窗）。圖層樹裡它是一層 [_HiddenLayer]：截圖時照圖層樹另外組一份畫面（不上螢幕），組的那一下讓這一層不加進去，
/// 組好就放回去，螢幕上的那一格照舊有它，也不必為了截圖多畫一格。
class AppShotHidden extends SingleChildRenderObjectWidget {
  const AppShotHidden({super.key, super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderShotHidden();
}

class _RenderShotHidden extends RenderProxyBox {
  @override
  bool get alwaysNeedsCompositing => child != null;

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null) {
      layer = null;
      return;
    }
    final hidden = layer is _HiddenLayer ? layer! as _HiddenLayer : _HiddenLayer();
    layer = hidden;
    context.pushLayer(hidden, (context, offset) => context.paintChild(child, offset), offset);
  }
}

/// [AppShotHidden] 的那一層：[_hidden] 時不把底下的加進畫面。掛在圖層樹上的都記在 [_attached]。
class _HiddenLayer extends ContainerLayer {
  static final _attached = <_HiddenLayer>{};

  bool _hidden = false;

  set hidden(bool value) {
    if (_hidden == value) return;
    _hidden = value;
    // 下一次組畫面時重新加這一層（不沿用上一次組好的那一份）。
    markNeedsAddToScene();
  }

  /// 組截圖的畫面時藏起掛著的每一層；傳回藏了哪些，組好之後交給 [showAll] 放回去。
  static List<_HiddenLayer> hideAll() {
    final hidden = [..._attached];
    for (final layer in hidden) {
      layer.hidden = true;
    }
    return hidden;
  }

  static void showAll(List<_HiddenLayer> hidden) {
    for (final layer in hidden) {
      layer.hidden = false;
    }
  }

  @override
  void attach(Object owner) {
    super.attach(owner);
    _attached.add(this);
  }

  @override
  void detach() {
    _attached.remove(this);
    super.detach();
  }

  @override
  void addToScene(ui.SceneBuilder builder) {
    if (_hidden) return;
    super.addToScene(builder);
  }
}

/// 截圖用的像素比：照裝置的，最多 2 倍（網頁端一樣）。
double shotRatio(double devicePixelRatio) => math.max(1, math.min(2, devicePixelRatio)).toDouble();

/// 截下整個 App（[AppShot] 那一層）：下一格畫完之後截，蓋好平台的框，編成 PNG。沒有 [AppShot]、截不成時是 null。
/// [colors] 是蓋平台框用的顏色（照現在的主題）。
Future<AppShotImage?> captureAppShot({required double devicePixelRatio, required TapColors colors}) async {
  final boundary = AppShot._registry.current;
  if (boundary == null || !boundary.attached) return null;
  final ready = Completer<({ui.Image image, List<Rect> holes, Size size})?>();
  var tries = 0;
  // 畫完一格之後截：圖層樹是最新的，不會截到改到一半的畫面。這一格之後又被標成要重畫的（只有除錯版查得到），等下一格。
  void grab(Duration _) {
    var dirty = false;
    assert(() {
      dirty = boundary.attached && boundary.debugNeedsPaint;
      return true;
    }());
    if (!boundary.attached || (dirty && tries >= 3)) {
      ready.complete(null);
      return;
    }
    if (dirty) {
      tries++;
      SchedulerBinding.instance.addPostFrameCallback(grab);
      SchedulerBinding.instance.scheduleFrame();
      return;
    }
    final holes = boundary.holes();
    final size = boundary.size;
    // 效能監看這類截圖裡不畫的（AppShotHidden）：toImage 先同步組好畫面才畫成圖，只在組的那一下藏起來，組好馬上放回去
    // （中間不會有一格上螢幕）。
    final hidden = _HiddenLayer.hideAll();
    final Future<ui.Image> taken;
    try {
      taken = boundary.toImage(pixelRatio: shotRatio(devicePixelRatio));
    } catch (_) {
      ready.complete(null);
      return;
    } finally {
      _HiddenLayer.showAll(hidden);
    }
    taken.then(
      (image) => ready.complete((image: image, holes: holes, size: size)),
      onError: (Object _) => ready.complete(null),
    );
  }

  SchedulerBinding.instance.addPostFrameCallback(grab);
  SchedulerBinding.instance.scheduleFrame();
  final shot = await ready.future;
  if (shot == null) return null;
  ui.Image image = shot.image;
  try {
    if (shot.holes.isNotEmpty) {
      final covered = await _cover(image, shot.holes, image.width / shot.size.width, colors);
      image.dispose();
      image = covered;
    }
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) return null;
    return AppShotImage(
      png: data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      width: shot.size.width.round(),
      height: shot.size.height.round(),
    );
  } catch (_) {
    return null;
  } finally {
    image.dispose();
  }
}

/// 在截圖上蓋住平台的框：淡灰底、細框，中間寫 [appShotHoleText]（框太小、放不下字時只蓋底色）。
Future<ui.Image> _cover(ui.Image shot, List<Rect> holes, double ratio, TapColors c) {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawImage(shot, Offset.zero, Paint());
  for (final hole in holes) {
    final rect = Rect.fromLTRB(hole.left * ratio, hole.top * ratio, hole.right * ratio, hole.bottom * ratio);
    canvas.drawRect(rect, Paint()..color = c.muted);
    canvas.drawRect(
      rect.deflate(ratio / 2),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = ratio
        ..color = c.border,
    );
    final painter = TextPainter(
      text: TextSpan(
        text: appShotHoleText,
        style: TapText.sans(13 * ratio, color: c.mutedFg),
      ),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
      maxLines: 2,
    )..layout(maxWidth: math.max(0, rect.width - 24 * ratio));
    if (painter.width > 0 && painter.height <= rect.height - 8 * ratio) {
      painter.paint(canvas, rect.center - Offset(painter.width / 2, painter.height / 2));
    }
    painter.dispose();
  }
  final picture = recorder.endRecording();
  return picture.toImage(shot.width, shot.height).whenComplete(picture.dispose);
}

/// 截圖前，鍵盤收完、沒有輸入框拿著焦點的樣子要維持多久才截。
const shotQuiet = Duration(milliseconds: 150);

/// 從讓輸入框失焦起最多等多久（鍵盤一直收不下去、焦點一直回去時，到了照樣截）。
const shotSettleLimit = Duration(milliseconds: 1500);

/// 截圖之前：先等選單、搜尋面板收完（它們收起時把焦點還給打開前的輸入卡），再收起鍵盤、讓輸入框失焦，等鍵盤收下去、
/// 輸入卡的框色退完（網頁端截圖時標注入口的選單早就收起、輸入框也不在焦點上）。
/// 鍵盤收完、沒有輸入框拿著焦點的樣子維持 [shotQuiet] 才算好，焦點回到輸入框的再讓它離開：
/// 防止 iOS 失焦後短時間內焦點又彈回輸入卡、鍵盤重新升起而被截進畫面（焦點從哪裡回去的
/// 沒查到，同樣的操作再試七次都沒有再遇到）。最多等 [shotSettleLimit]。
Future<void> settleForShot(BuildContext context) async {
  await Future<void>.delayed(const Duration(milliseconds: 280));
  final until = clock.now().add(shotSettleLimit);
  FocusManager.instance.primaryFocus?.unfocus();
  await Future<void>.delayed(const Duration(milliseconds: 220));
  DateTime? quiet;
  while (clock.now().isBefore(until)) {
    if (!context.mounted) return;
    final keyboard = View.maybeOf(context)?.viewInsets.bottom ?? 0;
    if (appInputFocused) {
      FocusManager.instance.primaryFocus?.unfocus();
      quiet = null;
    } else if (keyboard > 0) {
      quiet = null;
    } else {
      final since = quiet ??= clock.now();
      if (clock.now().difference(since) >= shotQuiet) return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}
