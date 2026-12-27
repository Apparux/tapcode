// 由 app/tool/spec/tokens.mjs 從 app/tool/design/tokens.css 產生，不要手改；設計變數改動後重跑那支腳本。
// 每個名稱對應設計來源的一個 CSS 變數（--brand-fg → brandFg）。計算值是 oklch 的顏色是 OklchColor（帶著 L、C、H，
// 在 oklch 裡混色時照它算，見 color_mix.dart）。
import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter/painting.dart';

import 'color_mix.dart' show OklchColor;

/// 預設主題一個外觀（淺色或深色）的顏色。
class TapColors {
  const TapColors({
    required this.bg,
    required this.surface,
    required this.fg,
    required this.fg2,
    required this.muted,
    required this.mutedFg,
    required this.bubble,
    required this.bubbleFg,
    required this.bubbleLink,
    required this.border,
    required this.borderStrong,
    required this.ring,
    required this.brand,
    required this.brandFill,
    required this.brandFg,
    required this.primary,
    required this.primaryFg,
    required this.brandSoft,
    required this.success,
    required this.warning,
    required this.warningSoft,
    required this.destructive,
    required this.destructiveFill,
    required this.termBg,
    required this.termBorder,
    required this.termFg,
    required this.termCursor,
    required this.termSelection,
    required this.termBlack,
    required this.termRed,
    required this.termGreen,
    required this.termYellow,
    required this.termBlue,
    required this.termMagenta,
    required this.termCyan,
    required this.termWhite,
    required this.termBrightBlack,
    required this.termBrightRed,
    required this.termBrightGreen,
    required this.termBrightYellow,
    required this.termBrightBlue,
    required this.termBrightMagenta,
    required this.termBrightCyan,
    required this.termBrightWhite,
    required this.appBg,
    required this.sessionBg,
    required this.sidebarBg,
    required this.sidebarBorder,
    required this.panelBg,
    required this.buttonHoverBg,
    required this.composerBg,
    required this.composerBorder,
    required this.codeBg,
    required this.codeFg,
    required this.codeBorder,
    required this.inlineCodeBg,
    required this.link,
    required this.selectionBg,
    required this.focusRing,
    required this.greetingFg,
    required this.hlKeyword,
    required this.hlString,
    required this.hlNumber,
    required this.hlComment,
    required this.hlFunction,
    required this.hlType,
    required this.hlAttr,
    required this.hlMeta,
    required this.hlAdd,
    required this.hlDel,
  });

  /// `--bg`
  final Color bg;

  /// `--surface`
  final Color surface;

  /// `--fg`
  final Color fg;

  /// `--fg-2`
  final Color fg2;

  /// `--muted`
  final Color muted;

  /// `--muted-fg`
  final Color mutedFg;

  /// `--bubble`
  final Color bubble;

  /// `--bubble-fg`
  final Color bubbleFg;

  /// `--bubble-link`
  final Color bubbleLink;

  /// `--border`
  final Color border;

  /// `--border-strong`
  final Color borderStrong;

  /// `--ring`
  final Color ring;

  /// `--brand`
  final Color brand;

  /// `--brand-fill`
  final Color brandFill;

  /// `--brand-fg`
  final Color brandFg;

  /// `--primary`
  final Color primary;

  /// `--primary-fg`
  final Color primaryFg;

  /// `--brand-soft`
  final Color brandSoft;

  /// `--success`
  final Color success;

  /// `--warning`
  final Color warning;

  /// `--warning-soft`
  final Color warningSoft;

  /// `--destructive`
  final Color destructive;

  /// `--destructive-fill`
  final Color destructiveFill;

  /// `--term-bg`
  final Color termBg;

  /// `--term-border`
  final Color termBorder;

  /// `--term-fg`
  final Color termFg;

  /// `--term-cursor`
  final Color termCursor;

  /// `--term-selection`
  final Color termSelection;

  /// `--term-black`
  final Color termBlack;

  /// `--term-red`
  final Color termRed;

  /// `--term-green`
  final Color termGreen;

  /// `--term-yellow`
  final Color termYellow;

  /// `--term-blue`
  final Color termBlue;

  /// `--term-magenta`
  final Color termMagenta;

  /// `--term-cyan`
  final Color termCyan;

  /// `--term-white`
  final Color termWhite;

  /// `--term-bright-black`
  final Color termBrightBlack;

  /// `--term-bright-red`
  final Color termBrightRed;

  /// `--term-bright-green`
  final Color termBrightGreen;

  /// `--term-bright-yellow`
  final Color termBrightYellow;

  /// `--term-bright-blue`
  final Color termBrightBlue;

  /// `--term-bright-magenta`
  final Color termBrightMagenta;

  /// `--term-bright-cyan`
  final Color termBrightCyan;

  /// `--term-bright-white`
  final Color termBrightWhite;

  /// `--app-bg`
  final Color appBg;

  /// `--session-bg`
  final Color sessionBg;

  /// `--sidebar-bg`
  final Color sidebarBg;

  /// `--sidebar-border`
  final Color sidebarBorder;

  /// `--panel-bg`
  final Color panelBg;

  /// `--button-hover-bg`
  final Color buttonHoverBg;

  /// `--composer-bg`
  final Color composerBg;

  /// `--composer-border`
  final Color composerBorder;

  /// `--code-bg`
  final Color codeBg;

  /// `--code-fg`
  final Color codeFg;

  /// `--code-border`
  final Color codeBorder;

  /// `--inline-code-bg`
  final Color inlineCodeBg;

  /// `--link`
  final Color link;

  /// `--selection-bg`
  final Color selectionBg;

  /// `--focus-ring`
  final Color focusRing;

  /// `--greeting-fg`
  final Color greetingFg;

  /// `--hl-keyword`
  final Color hlKeyword;

  /// `--hl-string`
  final Color hlString;

  /// `--hl-number`
  final Color hlNumber;

  /// `--hl-comment`
  final Color hlComment;

  /// `--hl-function`
  final Color hlFunction;

  /// `--hl-type`
  final Color hlType;

  /// `--hl-attr`
  final Color hlAttr;

  /// `--hl-meta`
  final Color hlMeta;

  /// `--hl-add`
  final Color hlAdd;

  /// `--hl-del`
  final Color hlDel;

  static const light = TapColors(
    bg: OklchColor(0xffffffff, 1, 0, 0),
    surface: OklchColor(0xfffafafb, 0.985, 0.002, 285.82),
    fg: OklchColor(0xff090910, 0.145, 0.014, 285.82),
    fg2: OklchColor(0xff41414a, 0.38, 0.014, 285.82),
    muted: OklchColor(0xfff3f3f5, 0.965, 0.003, 285.82),
    mutedFg: OklchColor(0xff686871, 0.52, 0.014, 285.82),
    bubble: OklchColor(0xfff0f0f4, 0.956, 0.005, 285.82),
    bubbleFg: OklchColor(0xff090910, 0.145, 0.014, 285.82),
    bubbleLink: OklchColor(0xff5e56de, 0.54, 0.2, 280),
    border: OklchColor(0xffe5e5e7, 0.922, 0.003, 285.82),
    borderStrong: OklchColor(0xffd4d4d7, 0.87, 0.005, 285.82),
    ring: OklchColor(0xffa0a0a9, 0.708, 0.014, 285.82),
    brand: OklchColor(0xff5e56de, 0.54, 0.2, 280),
    brandFill: OklchColor(0xff5e56de, 0.54, 0.2, 280),
    brandFg: OklchColor(0xfffafafa, 0.985, 0, 0),
    primary: OklchColor(0xff5e56de, 0.54, 0.2, 280),
    primaryFg: OklchColor(0xfffafafa, 0.985, 0, 0),
    brandSoft: OklchColor(0x175959de, 0.54, 0.2, 280),
    success: OklchColor(0xff00792f, 0.5, 0.15, 150.07),
    warning: OklchColor(0xffe68d00, 0.72, 0.17, 70),
    warningSoft: OklchColor(0x1fe68c00, 0.72, 0.17, 70),
    destructive: OklchColor(0xffd8000e, 0.55, 0.23, 27.33),
    destructiveFill: OklchColor(0xffd8000e, 0.55, 0.23, 27.33),
    termBg: Color(0xff1c1b22),
    termBorder: OklchColor(0xff2d2d33, 0.3, 0.01, 285),
    termFg: Color(0xffe4e4e7),
    termCursor: Color(0xffc4b5fd),
    termSelection: Color(0x55a88af9),
    termBlack: Color(0xff3f3f46),
    termRed: Color(0xfff87171),
    termGreen: Color(0xff4ade80),
    termYellow: Color(0xfffbbf24),
    termBlue: Color(0xff60a5fa),
    termMagenta: Color(0xffc084fc),
    termCyan: Color(0xff22d3ee),
    termWhite: Color(0xffd4d4d8),
    termBrightBlack: Color(0xff71717a),
    termBrightRed: Color(0xfffca5a5),
    termBrightGreen: Color(0xff86efac),
    termBrightYellow: Color(0xfffde047),
    termBrightBlue: Color(0xff93c5fd),
    termBrightMagenta: Color(0xffd8b4fe),
    termBrightCyan: Color(0xff67e8f9),
    termBrightWhite: Color(0xfffafafa),
    appBg: OklchColor(0xffffffff, 1, 0, 0),
    sessionBg: OklchColor(0xffffffff, 1, 0, 0),
    sidebarBg: OklchColor(0xfffafafb, 0.985, 0.002, 285.82),
    sidebarBorder: OklchColor(0xffe5e5e7, 0.922, 0.003, 285.82),
    panelBg: OklchColor(0xffffffff, 1, 0, 0),
    buttonHoverBg: OklchColor(0xfff3f3f5, 0.965, 0.003, 285.82),
    composerBg: OklchColor(0xffffffff, 1, 0, 0),
    composerBorder: OklchColor(0xffe5e5e7, 0.922, 0.003, 285.82),
    codeBg: Color(0xff1c1b22),
    codeFg: Color(0xffe4e4e7),
    codeBorder: OklchColor(0xff2d2d33, 0.3, 0.01, 285),
    inlineCodeBg: OklchColor(0xfff3f3f5, 0.965, 0.003, 285.82),
    link: OklchColor(0xff5e56de, 0.54, 0.2, 280),
    selectionBg: OklchColor(0x386057df, 0.54, 0.2, 280),
    focusRing: OklchColor(0x8c5f56de, 0.54, 0.2, 280),
    greetingFg: OklchColor(0xff090910, 0.145, 0.014, 285.82),
    hlKeyword: Color(0xffc4b5fd),
    hlString: Color(0xff86efac),
    hlNumber: Color(0xfffdba74),
    hlComment: Color(0xff8b8b94),
    hlFunction: Color(0xff93c5fd),
    hlType: Color(0xff67e8f9),
    hlAttr: Color(0xfff0abfc),
    hlMeta: Color(0xffa1a1aa),
    hlAdd: Color(0xff86efac),
    hlDel: Color(0xfffca5a5),
  );

  static const dark = TapColors(
    bg: OklchColor(0xff0e0e13, 0.165, 0.012, 285.82),
    surface: OklchColor(0xff090910, 0.145, 0.014, 285.82),
    fg: OklchColor(0xfffafafa, 0.985, 0, 0),
    fg2: OklchColor(0xffc3c3c9, 0.82, 0.008, 285.82),
    muted: OklchColor(0xff1e1e26, 0.24, 0.014, 285.82),
    mutedFg: OklchColor(0xffa0a0a9, 0.708, 0.014, 285.82),
    bubble: OklchColor(0xff23232b, 0.26, 0.015, 285.82),
    bubbleFg: OklchColor(0xfffafafa, 0.985, 0, 0),
    bubbleLink: OklchColor(0xffc4c4fd, 0.84, 0.08, 285),
    border: OklchColor(0xff25252d, 0.269, 0.014, 285.82),
    borderStrong: OklchColor(0xff37373f, 0.34, 0.014, 285.82),
    ring: OklchColor(0xff62626b, 0.5, 0.014, 285.82),
    brand: OklchColor(0xff9499fa, 0.72, 0.14, 280),
    brandFill: OklchColor(0xff645fdf, 0.56, 0.19, 280),
    brandFg: OklchColor(0xfffafafa, 0.985, 0, 0),
    primary: OklchColor(0xff645fdf, 0.56, 0.19, 280),
    primaryFg: OklchColor(0xfffafafa, 0.985, 0, 0),
    brandSoft: OklchColor(0x24959cf8, 0.72, 0.14, 280),
    success: OklchColor(0xff3fc168, 0.72, 0.17, 150),
    warning: OklchColor(0xfff5ae39, 0.8, 0.15, 75),
    warningSoft: OklchColor(0x1ff7ad3a, 0.8, 0.15, 75),
    destructive: OklchColor(0xffff6367, 0.7, 0.19, 22),
    destructiveFill: OklchColor(0xffdb2b33, 0.58, 0.21, 25),
    termBg: Color(0xff1c1b22),
    termBorder: OklchColor(0xff32323a, 0.32, 0.014, 285.82),
    termFg: Color(0xffe4e4e7),
    termCursor: Color(0xffc4b5fd),
    termSelection: Color(0x55a88af9),
    termBlack: Color(0xff3f3f46),
    termRed: Color(0xfff87171),
    termGreen: Color(0xff4ade80),
    termYellow: Color(0xfffbbf24),
    termBlue: Color(0xff60a5fa),
    termMagenta: Color(0xffc084fc),
    termCyan: Color(0xff22d3ee),
    termWhite: Color(0xffd4d4d8),
    termBrightBlack: Color(0xff71717a),
    termBrightRed: Color(0xfffca5a5),
    termBrightGreen: Color(0xff86efac),
    termBrightYellow: Color(0xfffde047),
    termBrightBlue: Color(0xff93c5fd),
    termBrightMagenta: Color(0xffd8b4fe),
    termBrightCyan: Color(0xff67e8f9),
    termBrightWhite: Color(0xfffafafa),
    appBg: OklchColor(0xff0e0e13, 0.165, 0.012, 285.82),
    sessionBg: OklchColor(0xff0e0e13, 0.165, 0.012, 285.82),
    sidebarBg: OklchColor(0xff090910, 0.145, 0.014, 285.82),
    sidebarBorder: OklchColor(0xff25252d, 0.269, 0.014, 285.82),
    panelBg: OklchColor(0xff0e0e13, 0.165, 0.012, 285.82),
    buttonHoverBg: OklchColor(0xff1e1e26, 0.24, 0.014, 285.82),
    composerBg: OklchColor(0xff0e0e13, 0.165, 0.012, 285.82),
    composerBorder: OklchColor(0xff25252d, 0.269, 0.014, 285.82),
    codeBg: Color(0xff1c1b22),
    codeFg: Color(0xffe4e4e7),
    codeBorder: OklchColor(0xff32323a, 0.32, 0.014, 285.82),
    inlineCodeBg: OklchColor(0xff1e1e26, 0.24, 0.014, 285.82),
    link: OklchColor(0xff9499fa, 0.72, 0.14, 280),
    selectionBg: OklchColor(0x38969bfa, 0.72, 0.14, 280),
    focusRing: OklchColor(0x8c9499fa, 0.72, 0.14, 280),
    greetingFg: OklchColor(0xfffafafa, 0.985, 0, 0),
    hlKeyword: Color(0xffc4b5fd),
    hlString: Color(0xff86efac),
    hlNumber: Color(0xfffdba74),
    hlComment: Color(0xff8b8b94),
    hlFunction: Color(0xff93c5fd),
    hlType: Color(0xff67e8f9),
    hlAttr: Color(0xfff0abfc),
    hlMeta: Color(0xffa1a1aa),
    hlAdd: Color(0xff86efac),
    hlDel: Color(0xfffca5a5),
  );

  /// 換掉其中幾個顏色（例如輸入權在另一台時，強調色換成說明灰：styles.css 的 `.dock-input.is-away`）。
  TapColors copyWith({
    Color? bg,
    Color? surface,
    Color? fg,
    Color? fg2,
    Color? muted,
    Color? mutedFg,
    Color? bubble,
    Color? bubbleFg,
    Color? bubbleLink,
    Color? border,
    Color? borderStrong,
    Color? ring,
    Color? brand,
    Color? brandFill,
    Color? brandFg,
    Color? primary,
    Color? primaryFg,
    Color? brandSoft,
    Color? success,
    Color? warning,
    Color? warningSoft,
    Color? destructive,
    Color? destructiveFill,
    Color? termBg,
    Color? termBorder,
    Color? termFg,
    Color? termCursor,
    Color? termSelection,
    Color? termBlack,
    Color? termRed,
    Color? termGreen,
    Color? termYellow,
    Color? termBlue,
    Color? termMagenta,
    Color? termCyan,
    Color? termWhite,
    Color? termBrightBlack,
    Color? termBrightRed,
    Color? termBrightGreen,
    Color? termBrightYellow,
    Color? termBrightBlue,
    Color? termBrightMagenta,
    Color? termBrightCyan,
    Color? termBrightWhite,
    Color? appBg,
    Color? sessionBg,
    Color? sidebarBg,
    Color? sidebarBorder,
    Color? panelBg,
    Color? buttonHoverBg,
    Color? composerBg,
    Color? composerBorder,
    Color? codeBg,
    Color? codeFg,
    Color? codeBorder,
    Color? inlineCodeBg,
    Color? link,
    Color? selectionBg,
    Color? focusRing,
    Color? greetingFg,
    Color? hlKeyword,
    Color? hlString,
    Color? hlNumber,
    Color? hlComment,
    Color? hlFunction,
    Color? hlType,
    Color? hlAttr,
    Color? hlMeta,
    Color? hlAdd,
    Color? hlDel,
  }) => TapColors(
    bg: bg ?? this.bg,
    surface: surface ?? this.surface,
    fg: fg ?? this.fg,
    fg2: fg2 ?? this.fg2,
    muted: muted ?? this.muted,
    mutedFg: mutedFg ?? this.mutedFg,
    bubble: bubble ?? this.bubble,
    bubbleFg: bubbleFg ?? this.bubbleFg,
    bubbleLink: bubbleLink ?? this.bubbleLink,
    border: border ?? this.border,
    borderStrong: borderStrong ?? this.borderStrong,
    ring: ring ?? this.ring,
    brand: brand ?? this.brand,
    brandFill: brandFill ?? this.brandFill,
    brandFg: brandFg ?? this.brandFg,
    primary: primary ?? this.primary,
    primaryFg: primaryFg ?? this.primaryFg,
    brandSoft: brandSoft ?? this.brandSoft,
    success: success ?? this.success,
    warning: warning ?? this.warning,
    warningSoft: warningSoft ?? this.warningSoft,
    destructive: destructive ?? this.destructive,
    destructiveFill: destructiveFill ?? this.destructiveFill,
    termBg: termBg ?? this.termBg,
    termBorder: termBorder ?? this.termBorder,
    termFg: termFg ?? this.termFg,
    termCursor: termCursor ?? this.termCursor,
    termSelection: termSelection ?? this.termSelection,
    termBlack: termBlack ?? this.termBlack,
    termRed: termRed ?? this.termRed,
    termGreen: termGreen ?? this.termGreen,
    termYellow: termYellow ?? this.termYellow,
    termBlue: termBlue ?? this.termBlue,
    termMagenta: termMagenta ?? this.termMagenta,
    termCyan: termCyan ?? this.termCyan,
    termWhite: termWhite ?? this.termWhite,
    termBrightBlack: termBrightBlack ?? this.termBrightBlack,
    termBrightRed: termBrightRed ?? this.termBrightRed,
    termBrightGreen: termBrightGreen ?? this.termBrightGreen,
    termBrightYellow: termBrightYellow ?? this.termBrightYellow,
    termBrightBlue: termBrightBlue ?? this.termBrightBlue,
    termBrightMagenta: termBrightMagenta ?? this.termBrightMagenta,
    termBrightCyan: termBrightCyan ?? this.termBrightCyan,
    termBrightWhite: termBrightWhite ?? this.termBrightWhite,
    appBg: appBg ?? this.appBg,
    sessionBg: sessionBg ?? this.sessionBg,
    sidebarBg: sidebarBg ?? this.sidebarBg,
    sidebarBorder: sidebarBorder ?? this.sidebarBorder,
    panelBg: panelBg ?? this.panelBg,
    buttonHoverBg: buttonHoverBg ?? this.buttonHoverBg,
    composerBg: composerBg ?? this.composerBg,
    composerBorder: composerBorder ?? this.composerBorder,
    codeBg: codeBg ?? this.codeBg,
    codeFg: codeFg ?? this.codeFg,
    codeBorder: codeBorder ?? this.codeBorder,
    inlineCodeBg: inlineCodeBg ?? this.inlineCodeBg,
    link: link ?? this.link,
    selectionBg: selectionBg ?? this.selectionBg,
    focusRing: focusRing ?? this.focusRing,
    greetingFg: greetingFg ?? this.greetingFg,
    hlKeyword: hlKeyword ?? this.hlKeyword,
    hlString: hlString ?? this.hlString,
    hlNumber: hlNumber ?? this.hlNumber,
    hlComment: hlComment ?? this.hlComment,
    hlFunction: hlFunction ?? this.hlFunction,
    hlType: hlType ?? this.hlType,
    hlAttr: hlAttr ?? this.hlAttr,
    hlMeta: hlMeta ?? this.hlMeta,
    hlAdd: hlAdd ?? this.hlAdd,
    hlDel: hlDel ?? this.hlDel,
  );
}

/// 陰影（淺色、深色各一組；每一層照 CSS 的 box-shadow）：欄位是畫在框外的那幾層（none 是空的），inset 的那幾層在 [insets]。
class TapShadows {
  const TapShadows({
    required this.shadowFloat,
    required this.shadowOverlay,
    required this.cardShadow,
    required this.buttonShadow,
    required this.bubbleShadow,
    required this.composerShadow,
    this.insets = const {},
  });

  /// `--shadow-float`
  final List<BoxShadow> shadowFloat;

  /// `--shadow-overlay`
  final List<BoxShadow> shadowOverlay;

  /// `--card-shadow`
  final List<BoxShadow> cardShadow;

  /// `--button-shadow`
  final List<BoxShadow> buttonShadow;

  /// `--bubble-shadow`
  final List<BoxShadow> bubbleShadow;

  /// `--composer-shadow`
  final List<BoxShadow> composerShadow;

  /// 各設計變數 inset 的那幾層（鍵是變數的名稱；沒有的是空的）：照 CSS 畫在框裡、底色之上（theme/inset_shadow.dart）。
  final Map<String, List<BoxShadow>> insets;

  /// [token] inset 的那幾層。
  List<BoxShadow> insetOf(String token) => insets[token] ?? const [];

  static const light = TapShadows(
    shadowFloat: [
      BoxShadow(color: Color(0x0d141414), offset: Offset(0, 1), blurRadius: 0.87, spreadRadius: 0),
      BoxShadow(color: Color(0x2e161621), offset: Offset(0, 12), blurRadius: 26.85, spreadRadius: -12),
    ],
    shadowOverlay: [
      BoxShadow(color: Color(0x0f111122), offset: Offset(0, 1), blurRadius: 0.87, spreadRadius: 0),
      BoxShadow(color: Color(0x47161620), offset: Offset(0, 24), blurRadius: 40.7, spreadRadius: -16),
    ],
    cardShadow: [],
    buttonShadow: [],
    bubbleShadow: [],
    composerShadow: [
      BoxShadow(color: Color(0x0d141414), offset: Offset(0, 1), blurRadius: 0.87, spreadRadius: 0),
      BoxShadow(color: Color(0x2e161621), offset: Offset(0, 12), blurRadius: 26.85, spreadRadius: -12),
    ],
  );

  static const dark = TapShadows(
    shadowFloat: [
      BoxShadow(color: Color(0x4d000000), offset: Offset(0, 1), blurRadius: 0.87, spreadRadius: 0),
      BoxShadow(color: Color(0x8c000000), offset: Offset(0, 16), blurRadius: 33.78, spreadRadius: -12),
    ],
    shadowOverlay: [
      BoxShadow(color: Color(0x59000000), offset: Offset(0, 1), blurRadius: 0.87, spreadRadius: 0),
      BoxShadow(color: Color(0xb3000000), offset: Offset(0, 24), blurRadius: 47.63, spreadRadius: -16),
    ],
    cardShadow: [],
    buttonShadow: [],
    bubbleShadow: [],
    composerShadow: [
      BoxShadow(color: Color(0x4d000000), offset: Offset(0, 1), blurRadius: 0.87, spreadRadius: 0),
      BoxShadow(color: Color(0x8c000000), offset: Offset(0, 16), blurRadius: 33.78, spreadRadius: -12),
    ],
  );
}

/// 尺寸（邏輯像素，介面縮放 1 倍時）：圓角、點擊範圍、列高。主題能改的那幾個（tokens.json 裡 themeable 的長度）照現在用的
/// 主題（[TapLengths.current]，theme/theme_sizes.dart 的 ThemeMetricsScope 換主題時換掉、整棵元件樹重建一次）。
abstract final class TapSizes {
  /// `--u`
  static const double u = 1;

  /// `--hit`
  static const double hit = 32;

  /// `--row`
  static const double row = 34;

  /// `--nav-pad`
  static const double navPad = 4;

  /// `--nav-row`
  static const double navRow = 30;

  /// `--nav-label`
  static const double navLabel = 26;

  /// `--key`
  static const double key = 30;

  /// `--field-font`
  static const double fieldFont = 14;

  /// `--radius-xs`
  static double get radiusXs => TapLengths.current.radiusXs;

  /// `--radius-sm`
  static double get radiusSm => TapLengths.current.radiusSm;

  /// `--radius-md`
  static double get radiusMd => TapLengths.current.radiusMd;

  /// `--radius-lg`
  static double get radiusLg => TapLengths.current.radiusLg;

  /// `--radius-xl`
  static double get radiusXl => TapLengths.current.radiusXl;

  /// `--radius-pill`
  static double get radiusPill => TapLengths.current.radiusPill;

  /// `--focus-ring-width`
  static double get focusRingWidth => TapLengths.current.focusRingWidth;

  /// `--focus-ring-offset`
  static double get focusRingOffset => TapLengths.current.focusRingOffset;

  /// `--ui-letter-spacing`
  static double get uiLetterSpacing => TapLengths.current.uiLetterSpacing;

  /// `--greeting-size`
  static double get greetingSize => TapLengths.current.greetingSize;

  /// `--quote-pad`
  static double get quotePad => TapLengths.current.quotePad;
}

/// 主題能改的長度（tokens.json 裡 themeable 的 length；邏輯像素，介面縮放 1 倍時）。各處經 [TapSizes] 讀現在的。
@immutable
class TapLengths {
  const TapLengths({
    required this.radiusXs,
    required this.radiusSm,
    required this.radiusMd,
    required this.radiusLg,
    required this.radiusXl,
    required this.radiusPill,
    required this.focusRingWidth,
    required this.focusRingOffset,
    required this.uiLetterSpacing,
    required this.greetingSize,
    required this.quotePad,
  });

  /// `--radius-xs`
  final double radiusXs;

  /// `--radius-sm`
  final double radiusSm;

  /// `--radius-md`
  final double radiusMd;

  /// `--radius-lg`
  final double radiusLg;

  /// `--radius-xl`
  final double radiusXl;

  /// `--radius-pill`
  final double radiusPill;

  /// `--focus-ring-width`
  final double focusRingWidth;

  /// `--focus-ring-offset`
  final double focusRingOffset;

  /// `--ui-letter-spacing`
  final double uiLetterSpacing;

  /// `--greeting-size`
  final double greetingSize;

  /// `--quote-pad`
  final double quotePad;

  /// 官方的「默认」（照網頁端量的）。
  static const official = TapLengths(
    radiusXs: 5,
    radiusSm: 8,
    radiusMd: 10,
    radiusLg: 12,
    radiusXl: 16,
    radiusPill: 999,
    focusRingWidth: 2,
    focusRingOffset: 2,
    uiLetterSpacing: 0,
    greetingSize: 24,
    quotePad: 0,
  );

  /// 現在用的主題的（theme/theme_sizes.dart 的 ThemeMetricsScope 換）。
  static TapLengths current = official;

  /// 換掉其中幾個。
  TapLengths copyWith({
    double? radiusXs,
    double? radiusSm,
    double? radiusMd,
    double? radiusLg,
    double? radiusXl,
    double? radiusPill,
    double? focusRingWidth,
    double? focusRingOffset,
    double? uiLetterSpacing,
    double? greetingSize,
    double? quotePad,
  }) => TapLengths(
    radiusXs: radiusXs ?? this.radiusXs,
    radiusSm: radiusSm ?? this.radiusSm,
    radiusMd: radiusMd ?? this.radiusMd,
    radiusLg: radiusLg ?? this.radiusLg,
    radiusXl: radiusXl ?? this.radiusXl,
    radiusPill: radiusPill ?? this.radiusPill,
    focusRingWidth: focusRingWidth ?? this.focusRingWidth,
    focusRingOffset: focusRingOffset ?? this.focusRingOffset,
    uiLetterSpacing: uiLetterSpacing ?? this.uiLetterSpacing,
    greetingSize: greetingSize ?? this.greetingSize,
    quotePad: quotePad ?? this.quotePad,
  );

  @override
  bool operator ==(Object other) =>
      other is TapLengths &&
      other.radiusXs == radiusXs &&
      other.radiusSm == radiusSm &&
      other.radiusMd == radiusMd &&
      other.radiusLg == radiusLg &&
      other.radiusXl == radiusXl &&
      other.radiusPill == radiusPill &&
      other.focusRingWidth == focusRingWidth &&
      other.focusRingOffset == focusRingOffset &&
      other.uiLetterSpacing == uiLetterSpacing &&
      other.greetingSize == greetingSize &&
      other.quotePad == quotePad;

  @override
  int get hashCode => Object.hashAll([
    radiusXs,
    radiusSm,
    radiusMd,
    radiusLg,
    radiusXl,
    radiusPill,
    focusRingWidth,
    focusRingOffset,
    uiLetterSpacing,
    greetingSize,
    quotePad,
  ]);
}
