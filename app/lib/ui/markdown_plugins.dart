// 插件給 Markdown 加的畫法（網頁端 web/src/markdown.ts 的 MarkdownFeatures 與 setMarkdownFeatures）：程式碼上色
// （代码高亮）、數學公式與 Mermaid 圖表（图表与公式）。插件宿主（lib/plugins/host.dart）照插件的開關換上或拿掉；每一則
// Markdown（對話、計畫、檔案預覽、复制为图片的卡片）都照它畫，換了就重畫（網頁端的 useMarkdownVersion）。沒有插件時
// 程式碼、公式、圖表都照原文。
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';

/// 程式碼上色：照語言把程式碼切成帶顏色的片段（只要設顏色、粗細、斜體；字型、字級、行高由程式碼區塊給），認不得的
/// 語言、太大時傳回 null，照原文的 code-fg 畫。[limit] 是不上色的大小（沒給時是對話的上限）。對應網頁端的 Highlighter。
typedef CodeHighlighter = TextSpan? Function(String code, String language, TapColors colors, {int? limit});

/// 數學公式：TeX 原文畫成元件（[display] 是單獨成段的；[style] 是周圍的字，字級與顏色照它）。寫法有誤時照原文顯示。
/// 對應網頁端的 MathRenderer。
typedef MathBuilder = Widget Function(String tex, {required bool display, required TextStyle style});

/// 插件會畫的圍欄區塊（例如 ```mermaid 畫成圖）：[source] 是區塊的原文，[dark] 是深色，[size] 是正文的字級。傳回的
/// 元件自己處理寫法有誤（照原文顯示）。對應網頁端的 BlockRenderer。
typedef BlockBuilder = Widget Function(String source, {required bool dark, required double size});

/// 現在接上的畫法。
@immutable
class MarkdownPlugins {
  const MarkdownPlugins({
    this.highlight,
    this.highlightLater,
    this.htmlHighlight,
    this.math,
    this.blocks = const {},
    this.blockSearchText = const {},
  });

  /// 「代码高亮」開著時的上色。
  final CodeHighlighter? highlight;

  /// 同一個上色寫成 HTML（hljs 的 span，跟網頁端插件的 highlight 一樣）：「导出对话」的 HTML 檔照它寫程式碼區塊
  /// （ui/markdown_html.dart）。認不得的語言、太大時傳回 null。
  final String? Function(String code, String language)? htmlHighlight;

  /// 同一個上色，大的檔案在背景算（檔案預覽用）。
  final Future<TextSpan?> Function(String code, String language, TapColors colors, {int? limit})? highlightLater;

  /// 「图表与公式」開著時的公式畫法；是 null 時 `$…$` 照原文顯示（不解析成公式）。
  final MathBuilder? math;

  /// 插件會畫的圍欄區塊，照語言（小寫）找；不在這裡的照程式碼區塊畫。
  final Map<String, BlockBuilder> blocks;

  /// 圍欄區塊的可見搜尋文字抽取器（例如「互动式卡片」只搜尋卡片可見文字，不把標籤與屬性名算入命中）。
  final Map<String, String Function(String source)> blockSearchText;
}

/// App 裡的那一份（網頁端 markdown.ts 的 features）。
final markdownPlugins = ValueNotifier<MarkdownPlugins>(const MarkdownPlugins());
