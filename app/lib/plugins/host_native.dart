// 原生與測試環境的插件綁定：同步啟用程式碼高亮、公式、Mermaid 圖表與 OpenUI 互動式卡片。
import '../ui/markdown_plugins.dart';
import 'code_highlight/highlight.dart' show highlightHtml;
import 'code_highlight/spans.dart';
import 'diagrams/math.dart';
import 'diagrams/mermaid.dart';
import 'ui_cards/ui_cards.dart' show openUiCardSearchText, uiCardBlock;

MarkdownPlugins buildPlatformMarkdownPlugins({required bool highlight, required bool math, bool uiCards = false}) =>
    MarkdownPlugins(
      highlight: highlight ? highlightCode : null,
      highlightLater: highlight ? highlightCodeLater : null,
      htmlHighlight: highlight ? _html : null,
      math: math ? mathView : null,
      blocks: {
        if (math) 'mermaid': mermaidBlock,
        if (uiCards) ...const {'openui': uiCardBlock, 'openui-lang': uiCardBlock},
      },
      blockSearchText: uiCards ? const {'openui': openUiCardSearchText, 'openui-lang': openUiCardSearchText} : const {},
    );

String? _html(String code, String language) => highlightHtml(code, language);
