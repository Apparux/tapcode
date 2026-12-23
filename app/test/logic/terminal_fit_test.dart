// 終端畫面的大小（logic/terminal_fit.dart）：一格的大小照 xterm.js 的算法；手機 402×874 上量到的數字（網頁端 shell
// 情境：.terminal 378×633.5、網格 372×624、62×48，一格 6×13）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/terminal_fit.dart';
import 'package:tap_code/theme/font_data.dart';

void main() {
  test('一格的大小：Inconsolata 的字寬是字級的一半；字高照上下高度取整數、乘行高捨去（各種像素比一樣）', () {
    for (final dpr in [1.0, 2.0, 3.0]) {
      expect(cellSizeOf(12, 1.1, dpr), (width: 6.0, height: 13.0));
    }
    // 這台的 Chromium 量到的上下高度：10px 是 9 + 2、13px 是 11 + 2、14px 是 12 + 3、16px 是 14 + 3。
    expect(cellSizeOf(10, 1.1, 1).height, 12);
    expect(cellSizeOf(13, 1.1, 1).height, 14);
    expect(cellSizeOf(14, 1.1, 1).height, 16);
    expect(cellSizeOf(16, 1.1, 1).height, 18);
    expect(cellSizeOf(13, 1.1, 1).width, 6.5);
    expect(cellSizeOf(13, 1, 1).height, 13);
  });

  test('其他等寬字體：照它的上下高度與字寬（網頁端換 monoFont 量到的列高：手機 12px）', () {
    MonoMetrics of(String family) => monoMetrics[family]!;
    // 網頁端（行高 1）：JetBrains Mono、Geist Mono、Fira Code、Maple Mono 一列 16，IBM Plex Mono 15，Inconsolata（1.1）13。
    expect(cellSizeOf(12, 1, 1, metrics: of('JetBrainsMono')).height, 16);
    expect(cellSizeOf(12, 1, 1, metrics: of('GeistMono')).height, 16);
    expect(cellSizeOf(12, 1, 1, metrics: of('FiraCode')).height, 16);
    expect(cellSizeOf(12, 1, 1, metrics: of('MapleMono')).height, 16);
    expect(cellSizeOf(12, 1, 1, metrics: of('IBMPlexMono')).height, 15);
    expect(cellSizeOf(12, 1.1, 3, metrics: of('Inconsolata')), (width: 6.0, height: 13.0));
    // 字寬 0.6em：12px 是 7.2（iPhone 的 Safari 照字型的寬；這台的 Chromium 把字寬取整成 7）。
    for (final family in ['JetBrainsMono', 'GeistMono', 'FiraCode', 'MapleMono', 'IBMPlexMono']) {
      expect(cellSizeOf(12, 1, 3, metrics: of(family)).width, closeTo(7.2, 1e-9));
    }
    // 基線：上下高度各自取整，多出來的平分在上下（JetBrains Mono 12px：12 + 4，一列 16 → 12）。
    expect(cellBaseline(12, 16, metrics: of('JetBrainsMono')), 12);
    expect(cellBaseline(12, 13), 10.5);
  });

  test('塞得下幾欄幾列：寬扣掉捲軸那一條（觸控 6、滑鼠 16）', () {
    final cell = cellSizeOf(12, 1.1, 3);
    expect(fitOf(378, 633.5, cell, touch: true), (cols: 62, rows: 48));
    expect(fitOf(378, 633.5, cell, touch: false), (cols: 60, rows: 48));
    expect(reportableFit(62, 48), isTrue);
    expect(reportableFit(9, 48), isFalse);
    expect(reportableFit(62, 1), isFalse);
  });

  test('PTY 比這台寬兩欄以上改用閱讀版；略寬時縮到剛好的寬度，比較窄時照原字級', () {
    final cell = cellSizeOf(12, 1.1, 3);
    expect(readerFor(120, 62), isTrue);
    expect(readerFor(64, 62), isFalse);
    expect(readerFor(65, 62), isTrue);
    expect(mirrorScale(378, 62, cell, touch: true, reader: false), 1);
    expect(mirrorScale(378, 64, cell, touch: true, reader: false), closeTo(378 / (64 * 6 + 6), 1e-9));
    expect(mirrorScale(378, 40, cell, touch: true, reader: false), 1);
    expect(mirrorScale(378, 120, cell, touch: true, reader: true), 1);
    expect(readerClip(62), 62);
    expect(readerClip(4), 10);
  });
}
