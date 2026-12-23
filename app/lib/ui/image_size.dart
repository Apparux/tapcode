// 圖的大小（縮圖排法、看圖的「整張放得下」都要先知道）。SVG 另外照它寫的寬高（或 viewBox）算。
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_svg/flutter_svg.dart';

/// 內容是 SVG（開頭跳過空白、XML 宣告與註解後有 `<svg`）：工具寫入的 .svg 檔，伺服器給的型別不一定可靠，照內容判斷。
bool isSvg(Uint8List bytes) {
  final head = utf8.decode(bytes.sublist(0, bytes.length < 1024 ? bytes.length : 1024), allowMalformed: true);
  return head.trimLeft().startsWith('<') && head.contains('<svg');
}

/// SVG 的大小：照它寫的寬高，沒寫時照 viewBox（flutter_svg 解析）。
Future<({double width, double height})> svgSizeOf(Uint8List bytes) async {
  final info = await vg.loadPicture(SvgBytesLoader(bytes), null);
  final size = (width: info.size.width, height: info.size.height);
  info.picture.dispose();
  return size;
}

/// SVG 在瀏覽器裡原本的大小（`<img>` 的 naturalWidth、naturalHeight，對齊 Chromium 行為）：照最外層 `<svg>` 的
/// width、height（px、pt、pc、in、cm、mm、em 或不寫單位；百分比算沒寫）。只寫一邊時另一邊照 viewBox 的比例，沒有 viewBox
/// 時是預設的 300 寬或 150 高；兩邊都沒寫時把 viewBox 的比例放進 300×150（`0 0 100 50` 是 300×150、`0 0 24 24` 是
/// 150×150、`0 0 400 100` 是 300×75），也沒有 viewBox 時是 300×150。右側欄「文件」的圖照這個大小畫、寫寬 × 高（網頁端
/// Preview.tsx 的 ImageView 照 naturalWidth）。
({double width, double height}) svgNaturalSize(Uint8List bytes) {
  final text = utf8.decode(bytes, allowMalformed: true);
  final tag = RegExp(r'<svg[\s>][^>]*', caseSensitive: false).firstMatch(text)?.group(0) ?? '';
  final attrs = <String, String>{
    for (final m in RegExp(r'''([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')''').allMatches(tag))
      m.group(1)!.toLowerCase(): m.group(2) ?? m.group(3) ?? '',
  };
  final width = _svgLength(attrs['width']);
  final height = _svgLength(attrs['height']);
  final box = (attrs['viewbox'] ?? '').trim().split(RegExp(r'[\s,]+')).map(double.tryParse).toList();
  final ratio = box.length == 4 && box.every((v) => v != null) && box[2]! > 0 && box[3]! > 0 ? box[2]! / box[3]! : null;
  if (width != null && height != null) return (width: width, height: height);
  if (width != null) return (width: width, height: ratio == null ? 150 : width / ratio);
  if (height != null) return (width: ratio == null ? 300 : height * ratio, height: height);
  if (ratio == null) return (width: 300, height: 150);
  return ratio >= 2 ? (width: 300, height: 300 / ratio) : (width: 150 * ratio, height: 150);
}

/// SVG 的長度換成 CSS 像素；百分比、認不得的單位是 null（算沒寫）。
double? _svgLength(String? value) {
  final m = RegExp(
    r'^\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)\s*(px|pt|pc|in|cm|mm|em)?\s*$',
    caseSensitive: false,
  ).firstMatch(value ?? '');
  if (m == null) return null;
  final number = double.parse(m.group(1)!);
  if (number < 0) return null;
  return number *
      switch (m.group(2)?.toLowerCase()) {
        'pt' => 4 / 3,
        'pc' => 16,
        'in' => 96,
        'cm' => 96 / 2.54,
        'mm' => 96 / 25.4,
        'em' => 16,
        _ => 1,
      };
}

/// 圖的大小：原生只讀檔頭（ImageDescriptor，不必整張解碼）；網頁版不支援 ImageDescriptor（丟錯），改成解出第一格
/// 看大小（縮圖不超過 1280×480，解一次不貴）。
Future<({double width, double height})> imageSizeOf(Uint8List bytes) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    final size = (width: descriptor.width.toDouble(), height: descriptor.height.toDouble());
    descriptor.dispose();
    return size;
  } catch (_) {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final frame = await codec.getNextFrame();
      final size = (width: frame.image.width.toDouble(), height: frame.image.height.toDouble());
      frame.image.dispose();
      return size;
    } finally {
      codec.dispose();
    }
  } finally {
    buffer.dispose();
  }
}
