// 會話欄底部「对话解析有未识别的记录」那一行（網頁端 web/src/parserApi.ts 的 noticeKey、parserNotice 與 ParserNotice.tsx 的
// 忽略）：後端自動體檢（開機後與每 6 小時）發現未識別的紀錄時提示第一個有未識別種類、而且這一組種類尚未被忽略的 CLI；
// 忽略後同一組不再提示，出現新的種類時再提示。測試在 test/logic/parser_notice_test.dart（搬自 parserApi.test.ts）。
import 'settings_nav.dart' show ParserBrief;

/// 一組未識別種類的記號：`CLI:種類|種類`（種類照字排）。
String parserNoticeKey(ParserBrief brief) => '${brief.agent}:${([...brief.unknown]..sort()).join('|')}';

/// 要提示的那一個：第一個有未識別種類、這一組尚未被忽略的 CLI；沒有時是 null。
({String agent, int count, String key})? parserNotice(List<ParserBrief>? briefs, List<String> dismissed) {
  for (final brief in briefs ?? const <ParserBrief>[]) {
    if (brief.unknown.isEmpty) continue;
    final key = parserNoticeKey(brief);
    if (dismissed.contains(key)) continue;
    return (agent: brief.agent, count: brief.unknown.length, key: key);
  }
  return null;
}

/// 按了「忽略」之後記著的：同一個 CLI 只記最新的一組（舊的那組沒用了），最多 20 組。
List<String> dismissParserNotice(List<String> dismissed, ({String agent, int count, String key}) notice) {
  final next = [
    for (final key in dismissed)
      if (!key.startsWith('${notice.agent}:')) key,
    notice.key,
  ];
  return next.length > 20 ? next.sublist(next.length - 20) : next;
}
