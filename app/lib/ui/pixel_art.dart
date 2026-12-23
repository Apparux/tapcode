// 像素圖（各 CLI 的吉祥物與 Tap-Code 的像素圖示）自己照方塊畫，不經 flutter_svg。
//
// 網頁端的圖（web/public/mascots/*.svg）帶 `shape-rendering="crispEdges"`，瀏覽器畫的時候不反鋸齒，方塊與方塊剛好
// 接上；flutter_svg 不支援這個屬性，每個方塊各自反鋸齒，邊落在像素中間時接縫會透出底色。
// 這裡讀同一份 SVG（assets/mascots/，跟網頁端同一份），
// 照它的方塊用不反鋸齒的筆畫：每個像素照中心落在哪個方塊裡決定顏色，跟瀏覽器的 crispEdges 一樣，沒有縫、邊是銳利的。
//
// 只認吉祥物用到的那幾樣：<svg viewBox>、<g fill>、<rect x y width height fill>、<path d fill>（M、L、H、V、Z，大小寫
// 都認）。顏色是 #rrggbb、#rrggbbaa 或 #rgb；其他的（漸層、變形）不認，畫的時候略過。
import 'package:flutter/widgets.dart';

/// 一張像素圖：viewBox 的寬高與照順序畫的形狀。
@immutable
class PixelArt {
  const PixelArt({required this.size, required this.shapes});

  /// viewBox 的寬高（吉祥物是 16×10，Tap-Code 的像素圖示 22×22）。
  final Size size;
  final List<PixelShape> shapes;

  /// 讀 SVG 的字：見檔案開頭說的那幾樣。讀不出 viewBox 時照 width、height。
  factory PixelArt.parse(String svg) {
    final text = svg.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
    final shapes = <PixelShape>[];
    var size = Size.zero;
    // 外層 <g> 的 fill 往裡面傳（每進一層記一份，出來時拿掉）。
    final fills = <Color?>[null];
    for (final tag in RegExp(r'<(/?)([a-zA-Z]+)((?:[^>"]|"[^"]*")*?)(/?)>').allMatches(text)) {
      final closing = tag.group(1)!.isNotEmpty;
      final name = tag.group(2)!;
      final selfClosing = tag.group(4)!.isNotEmpty;
      if (closing) {
        if (name == 'g' && fills.length > 1) fills.removeLast();
        continue;
      }
      final attrs = {
        for (final attr in RegExp(r'([\w:-]+)\s*=\s*"([^"]*)"').allMatches(tag.group(3)!))
          attr.group(1)!: attr.group(2)!,
      };
      final fill = attrs.containsKey('fill') ? _color(attrs['fill']!) : fills.last;
      switch (name) {
        case 'svg':
          final box = _numbers(attrs['viewBox'] ?? '');
          size = box.length == 4
              ? Size(box[2], box[3])
              : Size(_number(attrs['width']) ?? 0, _number(attrs['height']) ?? 0);
        case 'g':
          if (!selfClosing) fills.add(fill);
        case 'rect':
          final rect = Rect.fromLTWH(
            _number(attrs['x']) ?? 0,
            _number(attrs['y']) ?? 0,
            _number(attrs['width']) ?? 0,
            _number(attrs['height']) ?? 0,
          );
          if (fill != null && !rect.isEmpty) shapes.add(PixelShape(rect: rect, color: fill));
        case 'path':
          final path = _path(attrs['d'] ?? '');
          if (fill != null && path != null) shapes.add(PixelShape(path: path, color: fill));
      }
    }
    return PixelArt(size: size, shapes: shapes);
  }

  /// 畫進 [box]（照 [fit] 與 [alignment] 放）：不反鋸齒。
  void paint(Canvas canvas, Rect box, {BoxFit fit = BoxFit.fill, Alignment alignment = Alignment.center}) {
    if (size.isEmpty || box.isEmpty) return;
    final fitted = applyBoxFit(fit, size, box.size);
    final destination = alignment.inscribe(fitted.destination, box);
    final source = alignment.inscribe(fitted.source, Offset.zero & size);
    final sx = destination.width / source.width;
    final sy = destination.height / source.height;
    canvas.save();
    // 只有放不下、要裁掉一部分（cover、none）時才裁；fill、contain 整張都在框裡。
    if (source != Offset.zero & size) canvas.clipRect(destination);
    canvas.translate(destination.left - source.left * sx, destination.top - source.top * sy);
    canvas.scale(sx, sy);
    final paint = Paint()..isAntiAlias = false;
    for (final shape in shapes) {
      paint.color = shape.color;
      final rect = shape.rect;
      if (rect != null) {
        canvas.drawRect(rect, paint);
      } else {
        canvas.drawPath(shape.path!, paint);
      }
    }
    canvas.restore();
  }
}

/// 一個方塊（[rect]）或一段多邊形（[path]）與它的顏色。
@immutable
class PixelShape {
  const PixelShape({this.rect, this.path, required this.color}) : assert((rect == null) != (path == null));

  final Rect? rect;
  final Path? path;
  final Color color;
}

double? _number(String? text) => text == null ? null : double.tryParse(text.trim().replaceAll('px', ''));

List<double> _numbers(String text) => [
  for (final match in RegExp(r'-?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?').allMatches(text)) double.parse(match.group(0)!),
];

Color? _color(String text) {
  final value = text.trim();
  if (!value.startsWith('#')) return null;
  var hex = value.substring(1);
  if (hex.length == 3) hex = hex.split('').map((digit) => '$digit$digit').join();
  if (hex.length == 8) {
    final rgba = int.tryParse(hex, radix: 16);
    return rgba == null ? null : Color(((rgba & 0xff) << 24) | (rgba >> 8));
  }
  final rgb = hex.length == 6 ? int.tryParse(hex, radix: 16) : null;
  return rgb == null ? null : Color(0xff000000 | rgb);
}

/// 只有直線的路徑（M、L、H、V、Z，大寫是絕對座標、小寫是相對）；有不認得的命令時傳回 null（整段不畫）。
Path? _path(String d) {
  final path = Path();
  var x = 0.0;
  var y = 0.0;
  var startX = 0.0;
  var startY = 0.0;
  String? command;
  final tokens = RegExp(r'[A-Za-z]|-?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?').allMatches(d).map((m) => m.group(0)!);
  final queue = tokens.toList();
  var index = 0;
  double next() => double.parse(queue[index++]);
  bool hasNumber() => index < queue.length && !RegExp('[A-Za-z]').hasMatch(queue[index]);
  while (index < queue.length) {
    final token = queue[index];
    if (RegExp('[A-Za-z]').hasMatch(token)) {
      command = token;
      index++;
      if (command == 'Z' || command == 'z') {
        path.close();
        x = startX;
        y = startY;
        continue;
      }
    }
    if (command == null || !hasNumber()) return null;
    final relative = command == command.toLowerCase();
    switch (command.toUpperCase()) {
      case 'M':
        final dx = next();
        final dy = next();
        x = relative ? x + dx : dx;
        y = relative ? y + dy : dy;
        startX = x;
        startY = y;
        path.moveTo(x, y);
        // M 後面接著的數字對是 L。
        command = relative ? 'l' : 'L';
      case 'L':
        final dx = next();
        final dy = next();
        x = relative ? x + dx : dx;
        y = relative ? y + dy : dy;
        path.lineTo(x, y);
      case 'H':
        final dx = next();
        x = relative ? x + dx : dx;
        path.lineTo(x, y);
      case 'V':
        final dy = next();
        y = relative ? y + dy : dy;
        path.lineTo(x, y);
      default:
        return null;
    }
  }
  return path;
}

/// 讀過的像素圖（照資產的路徑記，整個 App 共用一份）。
final _arts = <String, PixelArt>{};
final _loading = <String, Future<PixelArt>>{};

/// 這張圖讀好了沒（讀好了直接拿）。
PixelArt? pixelArtOf(String asset) => _arts[asset];

/// 讀一張像素圖（同一張只讀一次）。
Future<PixelArt> loadPixelArt(AssetBundle bundle, String asset) =>
    _loading[asset] ??= bundle.loadString(asset, cache: false).then((text) => _arts[asset] = PixelArt.parse(text));

/// 把像素圖畫進自己的大小（[PixelArt.paint]）；圖沒換、放法沒換就不重畫。
class PixelArtPainter extends CustomPainter {
  const PixelArtPainter(this.art, {this.fit = BoxFit.fill, this.alignment = Alignment.center});

  final PixelArt art;
  final BoxFit fit;
  final Alignment alignment;

  @override
  void paint(Canvas canvas, Size size) => art.paint(canvas, Offset.zero & size, fit: fit, alignment: alignment);

  @override
  bool shouldRepaint(PixelArtPainter old) => !identical(old.art, art) || old.fit != fit || old.alignment != alignment;
}

/// 測試用：把讀好的圖清掉（換了資產的內容時）。
@visibleForTesting
void clearPixelArts() {
  _arts.clear();
  _loading.clear();
}
