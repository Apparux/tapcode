// 終端畫面的大小：一格多寬多高、這台的終端區塊塞得下幾欄幾列（回報給後端協商 PTY 的大小）、PTY 比這台寬時縮小或改用
// 閱讀版。對應 web/src/Terminal.tsx 的 apply（旁觀：照 PTY 原尺寸排版、縮到容器寬度）與 xterm.js 6 量字的方式。
//
// 一格的大小照 xterm.js 的 DOM 繪製（CharSizeService、DomRenderer._updateDimensions），字型的量法照設定的等寬字體
// （lib/theme/font_data.dart，由 tool/fonts/build.py 從打包的字型讀出）：
// - 字寬是 'W' 的寬：等寬字型每個字一樣寬，Inconsolata 是字級的一半（0.5em），JetBrains Mono 這類是 0.6em。
// - 字高是字型的上下高度（fontBoundingBoxAscent + Descent），在裝置像素上無條件進位，再乘行高、捨去。這台的 Chromium
//   量到上下高度各自是整數（12px 是 10 + 2），iPhone 的 Safari 照 WebKit 的寫法也是取整數的上下高度；Inconsolata 的上下
//   高度是 0.859em、0.190em。12px、行高 1.1：12 → 13.2 → 一列 13（裝置像素 3 倍時 36 → 39.6 → 39，也是 13）。
// - 一列的高、一格的寬換回 CSS 像素時照整個網格的大小四捨五入（css.canvas = round(device / dpr)），網格不會有半個像素。
import 'dart:math' as math;

import '../theme/font_data.dart';

/// Inconsolata 的量法（字型的 hhea 與 OS/2 typo 都是 859、190，字寬 500）：手機的預設等寬字體。
const inconsolataMetrics = (ascent: 0.859, descent: 0.190, advance: 0.5);

/// 終端網格的下伸保底（em）：打包的六套等寬字型下伸皆 >= 0.19（數值完全不變），自訂或系統量測字型下伸偏小時保底留足後備漢字下緣空間。
const cjkDescentFloor = 0.190;

/// 一格的大小（邏輯像素，跟網頁端的 CSS 像素一樣）。
typedef CellSize = ({double width, double height});

/// 一格的大小：[fontSize] 字級、[lineHeight] 行高（Inconsolata 是 1.1，見網頁端 fonts.ts）、[dpr] 裝置像素比、[metrics]
/// 等寬字型的量法（em）。
CellSize cellSizeOf(double fontSize, double lineHeight, double dpr, {MonoMetrics metrics = inconsolataMetrics}) {
  final ratio = dpr <= 0 ? 1.0 : dpr;
  final descent = math.max(metrics.descent, cjkDescentFloor);
  final charHeight = (fontSize * metrics.ascent).round() + (fontSize * descent).round();
  final deviceChar = (charHeight * ratio).ceilToDouble();
  final deviceCell = (deviceChar * lineHeight + 1e-9).floorToDouble();
  return (width: fontSize * metrics.advance, height: deviceCell / ratio);
}

/// 字的基線離一列頂端多遠：照 CSS 的 half-leading（上下高度各自取整，跟網頁端量到的一樣）。
double cellBaseline(double fontSize, double cellHeight, {MonoMetrics metrics = inconsolataMetrics}) {
  final ascent = (fontSize * metrics.ascent).roundToDouble();
  final descent = (fontSize * math.max(metrics.descent, cjkDescentFloor)).roundToDouble();
  return (cellHeight - ascent - descent) / 2 + ascent;
}

/// 文字網格右邊留給捲軸的寬度（網頁端的 scrollGutter）：觸控的細捲軸 4 加 2 的空隙，滑鼠是 xterm 的 14 加 2。
double scrollGutter({required bool touch}) => (touch ? 4 : 14) + 2;

/// 這個區塊塞得下幾欄幾列：寬扣掉捲軸那一條。
({int cols, int rows}) fitOf(double width, double height, CellSize cell, {required bool touch}) => (
  cols: math.max(0, ((width - scrollGutter(touch: touch)) / cell.width + 1e-9).floor()),
  rows: math.max(0, (height / cell.height + 1e-9).floor()),
);

/// 塞得下的欄列數能不能回報（太小的是還沒排好、或藏起來的會話）。
bool reportableFit(int cols, int rows) => cols >= 10 && rows >= 2;

/// PTY 比這台寬很多（電腦也在看，PTY 用電腦的全寬）：改用依本機寬度重新換行的閱讀版，不縮小也不左右捲動。
bool readerFor(int ptyCols, int fitCols) => ptyCols > fitCols + 2;

/// 閱讀版裁框線的欄數（網頁端的 clip：至少 10）。
int readerClip(int fitCols) => math.max(10, fitCols);

/// 旁觀時照 PTY 原尺寸排、縮到剛好的寬度（PTY 比容器小時照原字級、留白）；閱讀版不縮。網格右邊多一條捲軸的寬。
double mirrorScale(double boxWidth, int ptyCols, CellSize cell, {required bool touch, required bool reader}) {
  if (reader) return 1;
  final outer = ptyCols * cell.width + scrollGutter(touch: touch);
  return outer <= 0 ? 1 : math.min(1, boxWidth / outer);
}
