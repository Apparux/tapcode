// 終端的顏色：配色、256 色表、字對底色的對比調整。對應 web/src/ansi.ts 的 TerminalTheme、TERMINAL_THEME、ansiColor、
// contrastRatio、ensureContrast、drawsBackground，與 web/src/terminalPalette.ts 的 paletteFrom（App 只有預設主題，
// 配色從 tokens.dart 的 --term-* 來）。對話裡命令輸出的 SGR 解析（parseSgr、runColors）還沒搬。
//
// 跟網頁端的對照：網頁端的顏色是字串（`#rrggbb`、`rgb()`），這裡是 Color；ensureContrast 讀不懂的字串照原樣傳回
// 那一條在這裡沒有（Color 一定讀得懂）。透明度不算進對比，跟網頁端只取三色一樣。
import 'dart:math' as math;
import 'dart:ui' show Color;

import '../theme/tokens.dart';

/// 終端的配色：背景、前景、游標、選取與 16 色（名稱照 xterm）。
class TerminalPalette {
  const TerminalPalette({
    required this.background,
    required this.foreground,
    required this.cursor,
    required this.cursorAccent,
    required this.selection,
    required this.selectionInactive,
    required this.ansi,
  });

  /// 照預設主題的設計變數組出來（網頁端 paletteFrom 讀 --term-*）：游標上的字是底色；選取跟原生的一樣時，沒有焦點的
  /// 選取照原生的，不然淡成六成（fainter）。
  factory TerminalPalette.of(TapColors c) {
    final selection = c.termSelection;
    return TerminalPalette(
      background: c.termBg,
      foreground: c.termFg,
      cursor: c.termCursor,
      cursorAccent: c.termBg,
      selection: selection,
      selectionInactive: selection == nativePalette.selection
          ? nativePalette.selectionInactive
          : selection.a < 1
          ? selection.withAlpha((selection.a * 255 * 0.6).round())
          : selection,
      ansi: [
        c.termBlack,
        c.termRed,
        c.termGreen,
        c.termYellow,
        c.termBlue,
        c.termMagenta,
        c.termCyan,
        c.termWhite,
        c.termBrightBlack,
        c.termBrightRed,
        c.termBrightGreen,
        c.termBrightYellow,
        c.termBrightBlue,
        c.termBrightMagenta,
        c.termBrightCyan,
        c.termBrightWhite,
      ],
    );
  }

  final Color background;
  final Color foreground;
  final Color cursor;
  final Color cursorAccent;
  final Color selection;
  final Color selectionInactive;

  /// 16 色依序（SGR 30–37、90–97 與 256 色表的前 16 色）。
  final List<Color> ansi;
}

/// 原生終端的深色視窗（網頁端的 TERMINAL_THEME）：官方的主題與沒帶終端配色的主題包都用它。
const nativePalette = TerminalPalette(
  background: Color(0xff1c1b22),
  foreground: Color(0xffe4e4e7),
  cursor: Color(0xffc4b5fd),
  cursorAccent: Color(0xff1c1b22),
  selection: Color(0x55a78bfa),
  selectionInactive: Color(0x33a78bfa),
  ansi: [
    Color(0xff3f3f46),
    Color(0xfff87171),
    Color(0xff4ade80),
    Color(0xfffbbf24),
    Color(0xff60a5fa),
    Color(0xffc084fc),
    Color(0xff22d3ee),
    Color(0xffd4d4d8),
    Color(0xff71717a),
    Color(0xfffca5a5),
    Color(0xff86efac),
    Color(0xfffde047),
    Color(0xff93c5fd),
    Color(0xffd8b4fe),
    Color(0xff67e8f9),
    Color(0xfffafafa),
  ],
);

/// 256 色表裡的一色：前 16 色照終端的配色，其後是 6×6×6 色塊與 24 階灰。
Color ansiColor(int index, [TerminalPalette palette = nativePalette]) {
  if (index < 16) return palette.ansi[index];
  if (index < 232) {
    const steps = [0, 95, 135, 175, 215, 255];
    final value = index - 16;
    return Color.fromARGB(255, steps[value ~/ 36], steps[(value ~/ 6) % 6], steps[value % 6]);
  }
  final gray = 8 + (index - 232) * 10;
  return Color.fromARGB(255, gray, gray, gray);
}

int _red(Color color) => (color.r * 255).round();
int _green(Color color) => (color.g * 255).round();
int _blue(Color color) => (color.b * 255).round();

double _linear(int part) {
  final value = part / 255;
  return value <= 0.03928 ? value / 12.92 : math.pow((value + 0.055) / 1.055, 2.4).toDouble();
}

double _luminance(int r, int g, int b) => 0.2126 * _linear(r) + 0.7152 * _linear(g) + 0.0722 * _linear(b);

double _ratio(double a, double b) => (math.max(a, b) + 0.05) / (math.min(a, b) + 0.05);

/// 兩個顏色的對比度（WCAG）。
double contrastRatio(Color a, Color b) =>
    _ratio(_luminance(_red(a), _green(a), _blue(a)), _luminance(_red(b), _green(b), _blue(b)));

// 跟 xterm 一樣每次往黑或往白靠 10%，直到夠清楚或到底。
(int, int, int) _darker(int r, int g, int b, double background, double target) {
  while (_ratio(_luminance(r, g, b), background) < target && (r > 0 || g > 0 || b > 0)) {
    r -= (r * 0.1).ceil();
    g -= (g * 0.1).ceil();
    b -= (b * 0.1).ceil();
  }
  return (r, g, b);
}

(int, int, int) _lighter(int r, int g, int b, double background, double target) {
  while (_ratio(_luminance(r, g, b), background) < target && (r < 255 || g < 255 || b < 255)) {
    r = math.min(255, r + ((255 - r) * 0.1).ceil());
    g = math.min(255, g + ((255 - g) * 0.1).ceil());
    b = math.min(255, b + ((255 - b) * 0.1).ceil());
  }
  return (r, g, b);
}

final _readable = <(int, int, double), Color>{};

/// 字對底色不到 [target]（WCAG 對比度）時把字調亮或調暗，算法照 xterm 的 minimumContrastRatio：終端裡、手機的閱讀版
/// 都用這裡的結果。夠清楚的照原樣傳回（透明度照原樣）。
Color ensureContrast(Color fg, Color bg, [double target = 4.5]) {
  final key = (fg.toARGB32(), bg.toARGB32(), target);
  final known = _readable[key];
  if (known != null) return known;
  var result = fg;
  final backLight = _luminance(_red(bg), _green(bg), _blue(bg));
  final r = _red(fg), g = _green(fg), b = _blue(fg);
  final frontLight = _luminance(r, g, b);
  if (_ratio(frontLight, backLight) < target) {
    final toward = frontLight < backLight ? [_darker, _lighter] : [_lighter, _darker];
    final first = toward[0](r, g, b, backLight, target);
    final firstRatio = _ratio(_luminance(first.$1, first.$2, first.$3), backLight);
    final (int, int, int) picked;
    if (firstRatio >= target) {
      picked = first;
    } else {
      final second = toward[1](r, g, b, backLight, target);
      picked = firstRatio > _ratio(_luminance(second.$1, second.$2, second.$3), backLight) ? first : second;
    }
    result = Color.fromARGB(255, picked.$1, picked.$2, picked.$3);
  }
  if (_readable.length > 4000) _readable.clear();
  _readable[key] = result;
  return result;
}

/// 框線、方塊與 powerline 的符號：xterm 把它們當成畫出來的底色，不調對比（調了格子與框線會斷色）。只看一段文字裡是不是
/// 全是這種符號（或空白）。
bool drawsBackground(String text) {
  var found = false;
  for (final code in text.runes) {
    if ((code >= 0x2500 && code <= 0x259f) || (code >= 0xe0a4 && code <= 0xe0d6)) {
      found = true;
    } else if (String.fromCharCode(code).trim().isNotEmpty) {
      return false;
    }
  }
  return found;
}
