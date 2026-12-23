// 回覆選字（web/src/aside.ts 的 cleanQuote、quoteBlock、withQuote）：在對話裡選一段字，「引用」把它放進輸入卡
// （引用格式，接著寫）；「顺便问」從這段對話分叉出去唯讀地問（lib/pages/aside_sheet.dart）：asidePrompt、asideName、
// asideArgs，回答的讀法 answerText（web/src/crossReview.ts 的 reviewText）。
import '../api/models.dart' show Session;
import '../cli/index.dart';
import '../cli/session.dart' show LastSettings;
import 'session_actions.dart' show forkPlan;

/// 交給分出去的會話的那句話：引用的那段、你的問題，再提醒它只回答、不改檔案。
String asidePrompt(String quote, String question, {bool code = false}) =>
    '${quoteBlock(quote, code: code)}${question.trim()}\n\n（这是顺便问的：只回答这个问题，不用改文件。）';

/// 分出去的會話叫什麼：「顺便问：」加上問題的第一行（會話欄、輸入卡上方那一列寫它），最多 100 個字（照 JS 的
/// 字串長度，UTF-16）。
String asideName(String question) {
  final name = '顺便问：${question.trim().split('\n')[0].trim()}';
  return name.length > 100 ? name.substring(0, 100) : name;
}

/// 順便問的啟動參數：跟「分叉」一樣接著這段對話現在的樣子另開一段（模型、思考強度照最後用的），但唯讀。沒有對上
/// CLI 的對話時不能分叉，是 null。
List<String>? asideArgs(Session session, [LastSettings last = const LastSettings()]) {
  final plan = forkPlan(session, last);
  final cli = cliOf(session.agent);
  if (plan == null || cli == null) return null;
  return cli.asideArgs(plan);
}

/// 最後一次問了之後它說的話（對話紀錄的事件，後端的 JSON）：最後一則你的訊息之後的回覆接起來。
String answerText(List<Object?> events) {
  var start = 0;
  for (final (index, event) in events.indexed) {
    if (event is Map && event['kind'] == 'user') start = index + 1;
  }
  return [
    for (final event in events.skip(start))
      if (event is Map && event['kind'] == 'assistant' && event['text'] is String) event['text'] as String,
  ].join('\n');
}

/// 引用最多幾個字（太長的截掉，後面寫「…」）。
const quoteLimit = 4000;

final _lineEnd = RegExp(r'\s+$');

/// 選到的字整理一下：統一換行、去掉行尾空白、頭尾的空行與連續的空行，太長的截掉。程式碼保留每一行前面的縮排；
/// 其他的第一行前面的空白也去掉。
String cleanQuote(String text, {bool code = false, int limit = quoteLimit}) {
  final lines = text
      .replaceAll(RegExp(r'\r\n?'), '\n')
      .replaceAll('\u00a0', ' ')
      .split('\n')
      .map((line) => line.replaceFirst(_lineEnd, ''));
  var joined = lines.join('\n').replaceAll(RegExp(r'\n{3,}'), '\n\n').replaceAll(RegExp(r'^\n+|\n+$'), '');
  if (!code) joined = joined.trim();
  final chars = joined.runes.toList();
  return chars.length > limit ? '${String.fromCharCodes(chars.take(limit)).trimRight()}…' : joined;
}

/// 放進輸入卡的引用：每一行前面加「> 」（程式碼照原樣包在 ``` 裡），後面空一行讓你接著寫。
String quoteBlock(String text, {bool code = false}) {
  if (code) {
    final fence = text.contains('```') ? '````' : '```';
    return '$fence\n$text\n$fence\n\n';
  }
  return '${text.split('\n').map((line) => line.isEmpty ? '>' : '> $line').join('\n')}\n\n';
}

/// 草稿接上引用：沒有草稿時就是引用，有的話空一行接在後面。
String withQuote(String draft, String block) {
  final head = draft.replaceFirst(_lineEnd, '');
  return head.isEmpty ? block : '$head\n\n$block';
}
