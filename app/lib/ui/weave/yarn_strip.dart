// 小塊的布：對話裡一輪工作的織帶。
//
// 內容不變就只織一次：烘成圖片放在共用的快取裡，清單捲回來時直接用。織好之前先留出同樣大小的空位，不會推動下面的文字。
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../logic/yarn.dart';
import 'yarn_bolt.dart';

/// 烘好的小塊，照用過的先後留著，總共不超過 [_limit] 個位元組。
abstract final class YarnCache {
  static const _limit = 16 * 1024 * 1024;
  static final _images = <String, ui.Image>{};
  static final _weaving = <String, Future<ui.Image?>>{};
  static int _bytes = 0;

  static String keyOf(String signature, double thread) => '$signature@${thread.toStringAsFixed(3)}';

  /// 已經織好的（傳回自己的一份，用完要 dispose）。
  static ui.Image? peek(String key) {
    final hit = _images.remove(key);
    if (hit == null) return null;
    _images[key] = hit;
    return hit.clone();
  }

  static Future<ui.Image?> weave(String key, YarnCells cells, double thread) async {
    final hit = peek(key);
    if (hit != null) return hit;
    final done = await (_weaving[key] ??= _weave(key, cells, thread).whenComplete(() {
      // 不能把移除的那一個傳回去：它就是現在這個 Future，等自己永遠等不到
      _weaving.remove(key);
    }));
    return done == null ? null : peek(key);
  }

  static Future<ui.Image?> _weave(String key, YarnCells cells, double thread) async {
    final bolt = await YarnBolt.weave(cells);
    if (bolt == null) return null;
    final image = bolt.bake(thread);
    bolt.dispose();
    _images[key] = image;
    _bytes += image.width * image.height * 4;
    while (_bytes > _limit && _images.length > 1) {
      final old = _images.remove(_images.keys.first)!;
      _bytes -= old.width * old.height * 4;
      old.dispose();
    }
    return image;
  }

  /// 系統收回顯示記憶體之後重新織。
  static void clear() {
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
    _bytes = 0;
  }
}

/// 畫一小塊布，大小是 `cells × thread`。[signature] 相同就是同一塊。[grow] 為真時，內容變長會從左往右織出來。
class YarnStrip extends StatefulWidget {
  const YarnStrip({
    super.key,
    required this.cells,
    required this.signature,
    required this.thread,
    this.fade = 0,
    this.grow = false,
  });

  final YarnCells cells;
  final String signature;

  /// 一條紗多寬（邏輯像素）。
  final double thread;

  /// 褪色：0 是剛織好的顏色，1 是放久的顏色（融進頁面的底色）。
  final double fade;
  final bool grow;

  @override
  State<YarnStrip> createState() => _YarnStripState();
}

class _YarnStripState extends State<YarnStrip> {
  ui.Image? _image;
  String? _key;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(YarnStrip old) {
    super.didUpdateWidget(old);
    _sync();
  }

  void _sync() {
    final thread = widget.thread * MediaQuery.devicePixelRatioOf(context);
    final key = YarnCache.keyOf(widget.signature, thread);
    if (key == _key) return;
    _key = key;
    final hit = YarnCache.peek(key);
    if (hit != null) {
      _show(hit);
      return;
    }
    // 舊的先留著，新的織好再換，中間不閃
    YarnCache.weave(key, widget.cells, thread).then((image) {
      if (image == null) return;
      if (!mounted || _key != key) {
        image.dispose();
        return;
      }
      setState(() => _show(image));
    });
  }

  void _show(ui.Image image) {
    _image?.dispose();
    _image = image;
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = Size(widget.cells.width * widget.thread, widget.cells.height * widget.thread);
    Widget strip(double width) => CustomPaint(
      size: Size(width, size.height),
      painter: _StripPainter(_image, _image == null ? 0 : size.height / (_image!.height - 2), widget.fade),
    );
    if (!widget.grow || MediaQuery.disableAnimationsOf(context)) return strip(size.width);
    return TweenAnimationBuilder(
      tween: Tween(end: size.width),
      duration: const Duration(milliseconds: 420),
      curve: Curves.easeOutCubic,
      builder: (context, width, _) => strip(width),
    );
  }
}

class _StripPainter extends CustomPainter {
  _StripPainter(this.image, this.scale, this.fade);

  final ui.Image? image;

  /// 圖片的一個像素畫成多大。
  final double scale;
  final double fade;

  @override
  void paint(Canvas canvas, Size size) {
    final image = this.image;
    if (image == null) return;
    final width = size.width.clamp(0.0, image.width * scale), rect = Rect.fromLTWH(0, 0, width, size.height);
    final paint = Paint()
      ..filterQuality = FilterQuality.medium
      ..color = Color.fromRGBO(0, 0, 0, 1 - 0.5 * fade);
    canvas.drawImageRect(image, Rect.fromLTWH(0, 1, width / scale, image.height - 2), rect, paint);
  }

  @override
  bool shouldRepaint(_StripPainter old) => old.image != image || old.scale != scale || old.fade != fade;
}
