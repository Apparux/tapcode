// 線條圖示與彩色的像素圖。對應網頁端的 lucide-react 圖示（線寬照圖示大小，見 TapIconView.strokeFor）與
// web/public/mascots/ 的圖。像素圖照方塊不反鋸齒地畫（ui/pixel_art.dart，網頁端的 `shape-rendering="crispEdges"`），
// 方塊之間沒有縫。
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'icons.dart';
import 'pixel_art.dart';
import 'ui_scale.dart';
import '../theme/theme.dart';

export 'icons.dart';

/// 一個 lucide 圖示：大小、顏色照網頁端量到的寫，線寬照大小（[strokeFor]）。
class TapIconView extends StatelessWidget {
  const TapIconView(this.icon, {super.key, required this.size, required this.color, this.stroke});

  final TapIcon icon;
  final double size;
  final Color color;

  /// 線寬（24 格的畫布上）。null 照大小（[strokeFor]）；比 1.75 粗的取它與 [strokeFor] 較粗的那一個（小圖示原本個別加粗的
  /// 2、2.2 併入同一條規則，勾選、發送箭頭這類刻意加粗的照舊較粗）；比 1.75 細的照寫的（大圖示刻意畫細）。
  final double? stroke;

  /// Lucide 的 1.75 在 24px 上剛好，畫到介面常用的 11–14px 時線只剩 0.8–1px：比旁邊 13.5px 的字輕，在 1.25 倍這類
  /// 螢幕上發灰；畫大了又偏粗。照圖示在畫面上的大小（CSS 像素）給線寬：12px 起 2.2、14px 2、16px 1.85、18px 1.75、
  /// 20px 1.65、24px 起 1.5，中間照比例，取到 0.05（同一個大小畫出同一份 SVG，快取用得上）。
  static double strokeFor(double size) {
    var stroke = _strokes.last.$2;
    if (size <= _strokes.first.$1) {
      stroke = _strokes.first.$2;
    } else {
      for (var i = 1; i < _strokes.length; i++) {
        final (x1, y1) = _strokes[i];
        if (size > x1) continue;
        final (x0, y0) = _strokes[i - 1];
        stroke = y0 + (y1 - y0) * (size - x0) / (x1 - x0);
        break;
      }
    }
    return (stroke * 20).round() / 20;
  }

  static const _strokes = [(12.0, 2.2), (14.0, 2.0), (16.0, 1.85), (18.0, 1.75), (20.0, 1.65), (24.0, 1.5)];

  /// 這一顆實際畫的線寬。[size] 是元件的邏輯大小：電腦版整個畫面放大 14/13（ui/ui_scale.dart），照網頁端 CSS 像素寫的
  /// 大小乘過 [desktopPx]，這裡除回去，電腦與手機上同一顆圖示的線寬一樣。
  static double strokeOf(BuildContext context, double size, double? stroke) {
    final rule = strokeFor(UiScale.touchOf(context) ? size : size / desktopPx);
    if (stroke == null) return rule;
    return stroke > 1.75 && rule > stroke ? rule : stroke;
  }

  @override
  Widget build(BuildContext context) {
    final width = strokeOf(context, size, stroke);
    final svg =
        '<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" '
        'stroke="currentColor" stroke-width="$width" stroke-linecap="round" stroke-linejoin="round">${icon.body}</svg>';
    return SvgPicture.string(
      svg,
      width: size,
      height: size,
      theme: SvgTheme(currentColor: color),
    );
  }
}

/// 彩色的像素圖：Tap-Code 的圖示與各 CLI 的吉祥物。
enum Mascot {
  tapCode('assets/mascots/tap-code.svg'),
  crab('assets/mascots/crab.svg'),
  codex('assets/mascots/codex.svg'),
  antigravity(
    'assets/mascots/antigravity.svg',
    poses: {
      MascotPose.step: 'assets/mascots/antigravity-step.svg',
      MascotPose.hello: 'assets/mascots/antigravity-hello.svg',
    },
  );

  const Mascot(this.asset, {this.poses});

  final String asset;

  /// 僅使用已取得的官方姿勢，其餘狀態沿用原圖與既有位移動畫。
  final Map<MascotPose, String>? poses;

  /// 沒有專屬像素圖的 CLI 使用產品圖示，避免套用其他 CLI 的吉祥物。
  static Mascot named(String? name) =>
      values.where((mascot) => mascot.asset == 'assets/mascots/$name.svg').firstOrNull ?? tapCode;
}

/// 吉祥物的姿勢（網頁端 web/public/mascots/<名稱>-<姿勢>.svg）：坐著、踏步、眨眼、休息、揮手。null 是站著的那張。
enum MascotPose { sit, step, blink, rest, hello }

/// 產品的圖示（web/public/icon.svg）：設定關掉「像素小图」時，會話欄頂上畫它（`.brand img`，20×20、圓角 radius-xs）；
/// 開著時換成像素版（[Mascot.tapCode]）。
class BrandIcon extends StatelessWidget {
  const BrandIcon({super.key, required this.size});

  final double size;

  static const _svg =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect width="48" height="48" rx="11" fill="#0a0d12"/>'
      '<rect x=".35" y=".35" width="47.3" height="47.3" rx="10.65" fill="none" stroke="#2c343f" stroke-width=".7"/>'
      '<path d="M12.5 16.5 20 24l-7.5 7.5" fill="none" stroke="#e6edf3" stroke-width="3" stroke-linecap="round" '
      'stroke-linejoin="round"/><rect x="24.5" y="15" width="9.5" height="18" rx="1.5" fill="#79c0ff"/></svg>';

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(TapSizes.radiusXs * size / 20),
    child: SvgPicture.string(_svg, width: size, height: size),
  );
}

/// 彩色的像素圖（[Mascot] 與姿勢）：照 SVG 的方塊畫成不反鋸齒的方塊（見 ui/pixel_art.dart）。圖還沒讀進來時先空著（第一次
/// 用到某一隻時把牠的每個姿勢一起讀，之後換姿勢不用等；換姿勢時新的那張還沒好就先畫上一張）。
class MascotView extends StatefulWidget {
  const MascotView(
    this.mascot, {
    super.key,
    required this.width,
    required this.height,
    this.pose,
    this.fit = BoxFit.fill,
    this.alignment = Alignment.center,
  });

  final Mascot mascot;
  final double width;
  final double height;

  /// 姿勢：只有 CLI 的吉祥物有（Tap-Code 的圖示沒有）。
  final MascotPose? pose;

  /// 圖放進框裡的方式：輸入卡上的寵物照網頁端 `contain`、貼底（`center bottom / contain`）。
  final BoxFit fit;
  final Alignment alignment;

  /// 這一張的資產路徑（姿勢的圖是 `<名稱>-<姿勢>.svg`；Tap-Code 的圖示只有一張）。
  static String assetOf(Mascot mascot, MascotPose? pose) {
    if (mascot.poses case final poses?) return poses[pose] ?? mascot.asset;
    return pose == null || mascot == Mascot.tapCode
        ? mascot.asset
        : mascot.asset.replaceFirst('.svg', '-${pose.name}.svg');
  }

  @override
  State<MascotView> createState() => _MascotViewState();
}

/// 先把每隻吉祥物、每個姿勢讀好（之後第一次畫就有圖，不等一格）：元件測試在 test/flutter_test_config.dart 裡呼叫，截圖裡
/// 才不會缺了剛出現的那一隻（終端的浮水印在計時器之後才建出來）。
Future<void> preloadMascots(AssetBundle bundle) => Future.wait([
  for (final mascot in Mascot.values)
    for (final pose in [null, if (mascot != Mascot.tapCode) ...MascotPose.values])
      loadPixelArt(bundle, MascotView.assetOf(mascot, pose)),
]);

class _MascotViewState extends State<MascotView> {
  /// 上一次畫的（同一隻）：換姿勢時新的那張還沒讀好就先畫它，不閃一下空白。
  PixelArt? _last;
  Mascot? _lastOf;

  @override
  Widget build(BuildContext context) {
    final asset = MascotView.assetOf(widget.mascot, widget.pose);
    var art = pixelArtOf(asset);
    if (art == null) {
      _load(asset);
      if (_lastOf == widget.mascot) art = _last;
    } else {
      _last = art;
      _lastOf = widget.mascot;
    }
    return SizedBox(
      width: widget.width,
      height: widget.height,
      child: art == null
          ? null
          : CustomPaint(
              painter: PixelArtPainter(art, fit: widget.fit, alignment: widget.alignment),
            ),
    );
  }

  void _load(String asset) {
    final bundle = DefaultAssetBundle.of(context);
    final mascot = widget.mascot;
    // 同一隻的每個姿勢一起讀（寵物走路、眨眼時換得很快）。
    for (final pose in [null, if (mascot != Mascot.tapCode) ...MascotPose.values]) {
      final other = MascotView.assetOf(mascot, pose);
      if (other != asset) unawaited(loadPixelArt(bundle, other).then<void>((_) {}, onError: (_) {}));
    }
    unawaited(
      loadPixelArt(bundle, asset).then<void>((_) {
        if (mounted) setState(() {});
      }, onError: (_) {}),
    );
  }
}
