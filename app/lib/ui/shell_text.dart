// shell 命令照語法上色（切詞見 logic/shell.dart）。對應 web/src/ShellText.tsx 與 styles.css 的 `.sh-*`：
// - 一般的地方（步驟那一行、等你確認的命令）用主題自己的顏色：命令是正文色加粗、旗標與關鍵字是強調色、字串是成功色、
//   變數偏紅、運算子與註解淡一點。
// - 命令區塊（`.code.is-command`，終端的底）用終端常見的那一組亮色。網頁端寫的是 `var(--tc-*, 預設值)`：用了主題的終端
//   配色時是它對底色夠清楚的那一組（[TerminalTones]），不然是後面的預設值，這裡照抄那幾個色碼（不是設計變數，所以不在
//   tokens.dart 裡）。
import 'package:flutter/widgets.dart';

import '../logic/shell.dart';
import '../theme/theme.dart';
import 'controls.dart';

/// 把命令切成上好色的幾段；[code] 用在程式碼區塊（`c.codeBg` 底，依各主題已核對對比的 `c.codeFg` 與 `c.hl*` 上色），
/// [term] 是終端底色裡用的亮色組（[tones] 是主題的終端配色，沒有時照預設值）。文字照原樣，複製、搜尋不受影響。
List<InlineSpan> shellSpans(String text, TapColors c, {bool term = false, bool code = false, TerminalTones? tones}) => [
  for (final token in tokenizeShell(text))
    TextSpan(text: token.text, style: token.kind == null ? null : _style(token.kind!, c, term, code, tones)),
];

/// 命令前面的 `$ `（`.sh-prompt`，步驟展開後的命令區塊）：跟運算子同一個淡色。
TextSpan shellPrompt(TapColors c, {bool term = false, bool code = false, TerminalTones? tones}) =>
    TextSpan(text: r'$ ', style: _style(ShellKind.op, c, term, code, tones));

/// 等寬字是可變字型：加粗要另外指定 wght（見 TapText.mono）。
const _bold = [FontVariation('wght', 600)];

TextStyle _style(ShellKind kind, TapColors c, bool term, bool code, TerminalTones? tones) {
  // 註解是斜體，但等寬字型沒有斜體時照直的畫（網頁端 `font-synthesis: none`，不合成斜的）。
  final italic = TapText.code.italic ? FontStyle.italic : null;
  if (code) {
    return switch (kind) {
      ShellKind.cmd => TextStyle(color: c.codeFg, fontWeight: FontWeight.w600, fontVariations: _bold),
      ShellKind.flag => TextStyle(color: c.hlFunction),
      ShellKind.str => TextStyle(color: c.hlString),
      ShellKind.variable || ShellKind.env => TextStyle(color: c.hlAttr),
      ShellKind.kw => TextStyle(color: c.hlKeyword, fontWeight: FontWeight.w600, fontVariations: _bold),
      ShellKind.op => TextStyle(color: c.hlMeta),
      ShellKind.comment => TextStyle(color: c.hlComment, fontStyle: italic),
      ShellKind.heredoc => TextStyle(color: c.codeFg),
    };
  }
  if (term) {
    return switch (kind) {
      ShellKind.cmd => TextStyle(
        color: tones?.green ?? const Color(0xff86efac),
        fontWeight: FontWeight.w600,
        fontVariations: _bold,
      ),
      ShellKind.flag => TextStyle(color: tones?.blue ?? const Color(0xff93c5fd)),
      ShellKind.str => TextStyle(color: tones?.yellow ?? const Color(0xfffcd34d)),
      ShellKind.variable || ShellKind.env => TextStyle(color: tones?.magenta ?? const Color(0xfff0abfc)),
      ShellKind.kw => TextStyle(
        color: tones?.cyan ?? const Color(0xffc4b5fd),
        fontWeight: FontWeight.w600,
        fontVariations: _bold,
      ),
      ShellKind.op => TextStyle(color: tones?.brightBlack ?? const Color(0xffa1a1aa)),
      ShellKind.comment => TextStyle(color: tones?.brightBlack ?? const Color(0xff8b8b94), fontStyle: italic),
      ShellKind.heredoc => TextStyle(color: tones?.white ?? const Color(0xffd4d4d8)),
    };
  }
  return switch (kind) {
    ShellKind.cmd => TextStyle(color: c.fg, fontWeight: FontWeight.w600, fontVariations: _bold),
    ShellKind.flag => TextStyle(color: c.brand),
    ShellKind.str => TextStyle(color: c.success),
    ShellKind.variable || ShellKind.env => TextStyle(color: mix(c.destructive, 0.75, c.fg)),
    ShellKind.kw => TextStyle(color: c.brand, fontWeight: FontWeight.w600, fontVariations: _bold),
    ShellKind.op => TextStyle(color: c.mutedFg),
    ShellKind.comment => TextStyle(color: c.mutedFg, fontStyle: italic),
    ShellKind.heredoc => TextStyle(color: c.fg2),
  };
}
