// 「导出对话」的 HTML 跟網頁端一字不差（web/src/exportChat.ts 是規格）：同一份紀錄在網頁端「导出对话 → HTML → 下载」存下的
// 檔案。紀錄是測試後端裡的 Claude Code 會話（一般的回覆、「格式示例」、「公式与图表」三輪）：
// - transcript.json、web.html（web-steps.html 開著「包含工作过程」）：沒開插件。
// - transcript-highlight.json、web-highlight.html：開著「代码高亮」（程式碼區塊是 hljs 的 span）。
// 每一輪與「导出于」的時刻照跑的那台的時區寫，比之前換成同一串；長度一樣，大小（KB）照樣比。
// 以前 App 少了換行、有序清單的 `md-ol-2`、刪除線寫成 <del>、對齊寫成 align、單引號跳脫成 &#39;、程式碼沒上色（「共 2 轮 ·
// 4.7 KB」App 寫 4.5 KB）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart' show Json;
import 'package:tap_code/logic/export_chat.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/plugins/code_highlight/highlight.dart';
import 'package:tap_code/ui/markdown_html.dart';

/// 時刻換成同一串（各自照跑的那台的時區寫）。
String _clockless(String html) => html
    .replaceAll(RegExp(r'<time>\d{4}-\d{2}-\d{2} \d{2}:\d{2}</time>'), '<time>T</time>')
    .replaceAll(RegExp(r'导出于 \d{4}-\d{2}-\d{2} \d{2}:\d{2}'), '导出于 T');

List<ExportTurn> _turns(String path) => exportTurns(
  closeLastRound(
    buildTimeline([
      for (final json in jsonDecode(File(path).readAsStringSync()) as List) ?TranscriptEvent.fromJson(json as Json),
    ]).items,
  ),
);

const _meta = ExportMeta(
  title: '跑一下测试，看看哪里有问题',
  agent: 'Claude Code',
  project: 'web-app',
  model: 'Opus 5.5',
  exportedAt: 0,
);

/// 找差異時把 App 的那一份寫出來：EXPORT_DUMP=<資料夾> flutter test test/export_html_parity_test.dart
void _dump(String name, String html) {
  final folder = Platform.environment['EXPORT_DUMP'];
  if (folder != null) File('$folder/$name').writeAsStringSync(html);
}

void main() {
  test('沒開插件：跟網頁端下載的一樣', () {
    final app = toHtml(_meta, _turns('test/fixtures/export/transcript.json'), steps: false, markdown: markdownHtml);
    final web = File('test/fixtures/export/web.html').readAsStringSync();
    _dump('app.html', app);
    expect(_clockless(app), _clockless(web));
    expect(utf8.encode(app).length, utf8.encode(web).length);
  });

  test('包含工作过程：跟網頁端下載的一樣', () {
    final app = toHtml(_meta, _turns('test/fixtures/export/transcript.json'), steps: true, markdown: markdownHtml);
    final web = File('test/fixtures/export/web-steps.html').readAsStringSync();
    _dump('app-steps.html', app);
    expect(_clockless(app), _clockless(web));
    expect(utf8.encode(app).length, utf8.encode(web).length);
  });

  test('開著「代码高亮」：程式碼區塊照網頁端插件上色', () {
    final app = toHtml(
      _meta,
      _turns('test/fixtures/export/transcript-highlight.json'),
      steps: false,
      markdown: (text) => markdownHtml(text, highlight: highlightHtml),
    );
    final web = File('test/fixtures/export/web-highlight.html').readAsStringSync();
    _dump('app-highlight.html', app);
    // typescript 照 highlight.js 11.12 的規則（lib/plugins/code_highlight/languages/）：參數的名稱（`name:`）也跟網頁端插件
    // 一樣標成 attr，一字不差。
    expect(_clockless(app), _clockless(web));
    expect(utf8.encode(app).length, utf8.encode(web).length);
  });
}
