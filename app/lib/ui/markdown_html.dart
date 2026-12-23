// 回覆的 Markdown 寫成 HTML（「导出对话」的 HTML 檔，見 lib/logic/export_chat.dart 的 toHtml）。解析跟對話裡畫回覆的同一套
// （markdown.dart 的 parseMarkdown：markdown-it 的規則、不收原始 HTML、只把帶協定的網址變成連結），寫法照網頁端
// web/src/markdown.ts 的 renderMarkdown（`live: false`）一字不差，匯出的檔案跟網頁端的一樣大：
// - 換行照 markdown-it 的 renderToken：區塊的結尾標籤後面換行；開頭標籤後面接著的是字（段落、標題、表格的格子、緊湊清單的
//   項目）時不換行，接著的是另一個區塊時換行；緊湊清單的項目裡先有字、再接一個區塊（巢狀的清單）時，區塊前面補一個換行。
//   程式碼區塊與表格是 markdown-it 另外寫的規則：前面不補換行，表格（`<div class="md-table"><table>…</table></div>`）後面
//   也不換行。
// - 寫法：刪除線是 `<s>`、表格的對齊寫在 `style="text-align:…"`、空元素不加斜線、有序清單最大的編號有兩位數以上時加
//   `md-ol-2`、`md-ol-3`（markdown.ts 的 ordered_list_open）、連結另開分頁（target="_blank" rel="noopener noreferrer"）。
// - 跳脫照 markdown-it 的 escapeHtml（& < > "，單引號照原樣）；原始 HTML 照字顯示。
// - [highlight] 是「代码高亮」開著時的上色（照網頁端插件寫出 hljs 的 HTML）：標了語言的程式碼區塊照它寫，認不得的語言照原文。
import 'package:markdown/markdown.dart' as md;

import 'markdown.dart' show parseMarkdown;

/// 程式碼區塊上色寫成 HTML（字已經跳脫過）；認不得的語言是 null。
typedef HtmlHighlighter = String? Function(String code, String language);

/// markdown-it 的區塊（block token）：結尾標籤後面換行。
const _blocks = {
  'p',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'ul',
  'ol',
  'li',
  'pre',
  'blockquote',
  'table',
  'thead',
  'tbody',
  'tr',
  'th',
  'td',
  'hr',
};

/// Markdown 寫成 HTML。
String markdownHtml(String text, {HtmlHighlighter? highlight}) {
  final out = StringBuffer();
  _children(out, parseMarkdown(text), highlight);
  return out.toString();
}

/// 跳脫（markdown-it 的 escapeHtml：& < > "）。
String _escape(String text) =>
    text.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

bool _isBlock(md.Node node) => node is md.Element && _blocks.contains(node.tag);

/// 一串子節點：字（行內的）接著區塊時，區塊前面補一個換行（緊湊清單裡藏起來的段落後面，markdown-it 的 renderToken）；
/// 程式碼區塊與表格是另外的規則，不補。
void _children(StringBuffer out, List<md.Node> nodes, HtmlHighlighter? highlight) {
  var afterText = false;
  for (final node in nodes) {
    if (_isBlock(node)) {
      final tag = (node as md.Element).tag;
      if (afterText && tag != 'pre' && tag != 'table') out.write('\n');
      _block(out, node, highlight);
      afterText = false;
    } else {
      _inline(out, node);
      afterText = true;
    }
  }
}

void _block(StringBuffer out, md.Element node, HtmlHighlighter? highlight) {
  final tag = node.tag;
  final children = node.children ?? const <md.Node>[];
  switch (tag) {
    case 'hr':
      out.write('<hr>\n');
      return;
    case 'pre':
      // 圍欄、縮排的程式碼區塊（markdown-it 的 fence、code_block）：<pre><code class="language-…">…</code></pre>
      final code = children.whereType<md.Element>().firstOrNull;
      final content = code?.textContent ?? node.textContent;
      final classes = code?.attributes['class'];
      final language = classes != null && classes.startsWith('language-') ? classes.substring(9) : '';
      final lit = language.isEmpty ? null : highlight?.call(content, language);
      out.write('<pre><code${classes == null ? '' : ' class="${_escape(classes)}"'}>');
      out.write(lit ?? _escape(content));
      out.write('</code></pre>\n');
      return;
    case 'table':
      out.write('<div class="md-table"><table>');
      _children(out, children, highlight);
      out.write('</table></div>');
      return;
  }
  out.write('<$tag');
  _attributes(out, node);
  out.write('>');
  // 開頭標籤後面：接著字、或馬上結束（`<li></li>`）不換行，接著區塊換行。
  if (children.isNotEmpty && _isBlock(children.first)) out.write('\n');
  _children(out, children, highlight);
  out.write('</$tag>\n');
}

void _attributes(StringBuffer out, md.Element node) {
  final attributes = <String, String>{};
  for (final MapEntry(:key, :value) in node.attributes.entries) {
    // 表格的對齊：markdown-it 寫成 style。
    if (key == 'align' && (node.tag == 'th' || node.tag == 'td')) {
      attributes['style'] = 'text-align:$value';
    } else {
      attributes[key] = value;
    }
  }
  if (node.tag == 'ol') {
    // 有序清單：這一層最大的編號有幾位數（markdown.ts 的 ordered_list_open）。
    final start = int.tryParse(attributes['start'] ?? '') ?? 1;
    final count = (node.children ?? const <md.Node>[]).whereType<md.Element>().where((e) => e.tag == 'li').length;
    final digits = '${start > start + count - 1 ? start : start + count - 1}'.length;
    if (digits > 1) attributes['class'] = digits > 2 ? 'md-ol-3' : 'md-ol-2';
  }
  if (node.tag == 'a') {
    attributes['target'] = '_blank';
    attributes['rel'] = 'noopener noreferrer';
  }
  if (node.tag == 'img') {
    // markdown-it 的順序：src、alt、title。
    final ordered = {
      'src': attributes['src'] ?? '',
      'alt': attributes['alt'] ?? '',
      if (attributes['title'] != null) 'title': attributes['title']!,
    };
    attributes
      ..clear()
      ..addAll(ordered);
  }
  for (final MapEntry(:key, :value) in attributes.entries) {
    out.write(' $key="${_escape(value)}"');
  }
}

void _inline(StringBuffer out, md.Node node) {
  if (node is md.Text) {
    out.write(_escape(node.text));
    return;
  }
  if (node is! md.Element) {
    out.write(_escape(node.textContent));
    return;
  }
  final tag = node.tag == 'del' ? 's' : node.tag;
  if (tag == 'br') {
    out.write('<br>\n');
    return;
  }
  out.write('<$tag');
  _attributes(out, node);
  out.write('>');
  if (tag == 'img') return;
  for (final child in node.children ?? const <md.Node>[]) {
    _inline(out, child);
  }
  out.write('</$tag>');
}
