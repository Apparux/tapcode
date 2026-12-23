// 圖片標注（傳給 CLI 之前在截圖上圈、畫箭頭、寫字）：標注的資料與算法。對應 web/src/markup.ts（drawMark 的畫法在
// lib/ui/markup_paint.dart）。座標一律是畫布的像素。
import 'dart:math' as math;
import 'dart:ui' show Offset;

enum MarkTool { pen, rect, ellipse, arrow, text }

/// 一筆標注：筆畫（[points]）、形狀（[from] 到 [to]）或文字（[at] 寫 [text]，字級 [size]）。
sealed class Mark {
  const Mark(this.color);

  /// 顏色（#rrggbb，見 [markColors]）。
  final String color;
  MarkTool get tool;
}

class PenMark extends Mark {
  PenMark({required String color, required this.width, required this.points}) : super(color);

  final double width;

  /// 手指經過的點（畫的途中一直接上去）。
  final List<Offset> points;

  @override
  MarkTool get tool => MarkTool.pen;
}

class ShapeMark extends Mark {
  ShapeMark({required this.tool, required String color, required this.width, required this.from, required this.to})
    : assert(tool == MarkTool.rect || tool == MarkTool.ellipse || tool == MarkTool.arrow),
      super(color);

  @override
  final MarkTool tool;
  final double width;
  final Offset from;

  /// 拖到哪裡（畫的途中一直換）。
  Offset to;
}

class TextMark extends Mark {
  const TextMark({required String color, required this.size, required this.at, required this.text}) : super(color);

  final double size;
  final Offset at;
  final String text;

  @override
  MarkTool get tool => MarkTool.text;
}

/// 顏色（網頁端的 COLORS）：值與無障礙名稱。
const markColors = [
  (value: '#ff3b30', label: '红色'),
  (value: '#ffd60a', label: '黄色'),
  (value: '#30d158', label: '绿色'),
  (value: '#0a84ff', label: '蓝色'),
  (value: '#ffffff', label: '白色'),
  (value: '#1c1c1e', label: '黑色'),
];

/// 畫布的像素大小：太大的圖縮小（iOS 的 canvas 上限約 1677 萬像素，邊長也別超過 4096）。App 照網頁端一樣縮，
/// 輸出的檔案大小也跟網頁端相當。
({int width, int height}) canvasSize(num width, num height, {num side = 4096, num area = 16000000}) {
  final scale = math.min(1.0, math.min(side / math.max(width, height), math.sqrt(area / (width * height))));
  return (width: math.max(1, (width * scale).round()), height: math.max(1, (height * scale).round()));
}

/// 整張放進 box（等比例）的顯示大小。
({double width, double height}) fitBox(num width, num height, num boxWidth, num boxHeight) {
  final scale = math.max(0.0, math.min(boxWidth / width, boxHeight / height));
  return (width: (width * scale).floorToDouble(), height: (height * scale).floorToDouble());
}

/// 線條粗細與文字大小跟著圖的大小走：手機截圖、電腦截圖縮到螢幕上看起來差不多粗。
double strokeWidth(num width, num height) => math.max(3, (math.min(width, height) / 100).round()).toDouble();
double textSize(num width, num height) => math.max(16, (math.min(width, height) / 22).round()).toDouble();

/// 箭頭的三角形（尖端在 to）；線太短時沒有箭頭。
(Offset, Offset, Offset)? arrowHead(Offset from, Offset to, double width) {
  final dx = to.dx - from.dx;
  final dy = to.dy - from.dy;
  final length = math.sqrt(dx * dx + dy * dy);
  if (length < 1) return null;
  final head = math.min(length * 0.6, math.max(width * 4.5, 14));
  final angle = math.atan2(dy, dx);
  const spread = math.pi / 6.5;
  return (
    to,
    Offset(to.dx - head * math.cos(angle - spread), to.dy - head * math.sin(angle - spread)),
    Offset(to.dx - head * math.cos(angle + spread), to.dy - head * math.sin(angle + spread)),
  );
}

/// 標注是不是小到可以當成誤觸（形狀拖不到 4 像素）。
bool tiny(Mark mark) => switch (mark) {
  ShapeMark(:final from, :final to) => (to - from).distance < 4,
  _ => false,
};

/// 淺色字配深色描邊、深色字配淺色描邊，畫在什麼底上都看得到：傳回描邊的 ARGB（rgb(0 0 0 / 0.78) 或
/// rgb(255 255 255 / 0.92)）。
int outlineFor(String color) {
  final hex = color.replaceFirst('#', '');
  final channels = [
    for (final at in [0, 2, 4]) int.parse(hex.substring(at, at + 2), radix: 16) / 255,
  ];
  final light = 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2] > 0.55;
  return light ? 0xc7000000 : 0xebffffff;
}

/// 顏色字串換成 ARGB。
int argbOf(String color) => 0xff000000 | int.parse(color.replaceFirst('#', ''), radix: 16);

/// 存檔的檔名：去掉上傳時加的隨機標記，後面接「标注」。
String markedName(String name, bool jpeg) {
  final stem = name
      .replaceFirst(RegExp(r'\.[^./]+$'), '')
      .replaceFirst(RegExp(r'-[0-9a-f]{6,32}$'), '')
      .replaceFirst(RegExp(r'-标注$'), '');
  return '${stem.isEmpty ? 'image' : stem}-标注.${jpeg ? 'jpg' : 'png'}';
}

/// 原圖是不是 JPEG（標好的照原本的格式存：照片存成 PNG 會大好幾倍）。
bool isJpegName(String name) => RegExp(r'\.jpe?g$', caseSensitive: false).hasMatch(name);
