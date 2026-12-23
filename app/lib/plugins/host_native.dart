// 原生與測試環境的插件綁定：同步啟用程式碼高亮、公式與 Mermaid 圖表。
import '../ui/markdown_plugins.dart';
import 'code_highlight/highlight.dart' show highlightHtml;
import 'code_highlight/spans.dart';
import 'diagrams/math.dart';
import 'diagrams/mermaid.dart';

MarkdownPlugins buildPlatformMarkdownPlugins({required bool highlight, required bool math}) => MarkdownPlugins(
  highlight: highlight ? highlightCode : null,
  highlightLater: highlight ? highlightCodeLater : null,
  htmlHighlight: highlight ? _html : null,
  math: math ? mathView : null,
  blocks: math ? const {'mermaid': mermaidBlock} : const {},
);

String? _html(String code, String language) => highlightHtml(code, language);
