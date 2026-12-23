// 搬自 web/src/ansi.test.ts 的 ensureContrast、drawsBackground、ansiColor：同一批案例、同樣的預期值（網頁端的顏色是
// 字串，這裡換成同一個值的 Color；讀不懂的字串照原樣傳回那一條在這裡沒有）。另加 App 的配色從設計變數組出來。
import 'dart:ui' show Color;

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/ansi.dart';
import 'package:tap_code/theme/tokens.dart';

Color rgb(int r, int g, int b) => Color.fromARGB(255, r, g, b);

void main() {
  group('ensureContrast', () {
    test('leaves readable colors alone and moves faint ones toward black or white', () {
      expect(ensureContrast(const Color(0xff000000), const Color(0xffffffff)), const Color(0xff000000));
      expect(ensureContrast(nativePalette.ansi[1], nativePalette.background), nativePalette.ansi[1]);
      final darker = ensureContrast(const Color(0xffc08c3a), const Color(0xfffaf9f5));
      expect(contrastRatio(darker, const Color(0xfffaf9f5)), greaterThanOrEqualTo(4.5));
      expect(
        contrastRatio(darker, const Color(0xff000000)),
        lessThan(contrastRatio(const Color(0xffc08c3a), const Color(0xff000000))),
      );
      final lighter = ensureContrast(const Color(0xff3f3f46), const Color(0xff1c1b22));
      expect(contrastRatio(lighter, const Color(0xff1c1b22)), greaterThanOrEqualTo(4.5));
      // 往一邊到底還不夠時往另一邊：中灰底上的中灰字。
      final gray = ensureContrast(const Color(0xff777777), const Color(0xff767676));
      expect(contrastRatio(gray, const Color(0xff767676)), greaterThanOrEqualTo(4.5));
    });

    test('knows which glyphs draw backgrounds', () {
      expect(drawsBackground('──┬─ █▀'), isTrue);
      expect(drawsBackground('─ a'), isFalse);
      expect(drawsBackground('   '), isFalse);
    });
  });

  test('ansiColor follows the xterm 256-color table', () {
    expect(ansiColor(1), nativePalette.ansi[1]);
    expect(ansiColor(16), rgb(0, 0, 0));
    expect(ansiColor(140), rgb(175, 135, 215));
    expect(ansiColor(231), rgb(255, 255, 255));
    expect(ansiColor(232), rgb(8, 8, 8));
    expect(ansiColor(255), rgb(238, 238, 238));
  });

  test('網頁端量到的：反白預設色（xterm.js 拿前景比前景）調成 #606061；紅底上的字調暗', () {
    // shell 情境量到的 `inverse`（c=#606061 bg=#e4e4e7）與 `b41`（c=#313132 bg=#f87171）。
    expect(ensureContrast(nativePalette.foreground, nativePalette.foreground), const Color(0xff606061));
    expect(ensureContrast(nativePalette.foreground, nativePalette.ansi[1]), const Color(0xff313132));
    expect(ensureContrast(nativePalette.foreground, nativePalette.ansi[0]), nativePalette.foreground);
  });

  test('App 的配色照預設主題的 --term-*：淺色、深色一樣，就是原生的那一組', () {
    for (final colors in [TapColors.light, TapColors.dark]) {
      final palette = TerminalPalette.of(colors);
      expect(palette.background, nativePalette.background);
      expect(palette.foreground, nativePalette.foreground);
      expect(palette.cursor, nativePalette.cursor);
      expect(palette.cursorAccent, palette.background);
      expect(palette.ansi, nativePalette.ansi);
      // 選取：設計變數換算過（oklch），跟原生的差一點點；沒有焦點的淡成六成。
      expect(palette.selectionInactive.a, closeTo(0x33 / 255, 1 / 255));
    }
  });
}
