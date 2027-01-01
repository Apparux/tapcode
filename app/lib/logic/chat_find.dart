// 對話內搜尋的純邏輯（web/src/chatFind.ts，與 ChatSearch.tsx、Conversation.tsx 從資料數符合處的部分）：比對不分大小寫；
// 每一項拆成畫面上看得到的幾段字（[FindBlock]），從資料數有幾處，跟畫面上標示的一致（清單只畫畫面附近的項目）。
// 簡繁視為相同：對照表由插件提供（語言轉換，見 state/search_folding.dart），逐字轉換，長度不變，位置才對得回原文。
import '../state/search_folding.dart';
import 'diff.dart' show DiffRow, hunkRows;
import 'transcript.dart';

/// 有漢字（網頁端 chatFind.ts 的 HAN）：關鍵字有漢字時才載入簡繁對照。
final han = RegExp(r'\p{Script=Han}', unicode: true);

/// 搜尋用的正規化：照對照表逐字換過（例如繁體換成簡體）、小寫；換了會變長的字保持原樣，位置與原文一一對應（網頁端
/// foldText）。[map] 沒給時用載好的那一份（[searchFolding]）。
String foldText(String text, [Map<String, String>? map]) {
  final table = map ?? searchFolding.map;
  final out = StringBuffer();
  for (final rune in text.runes) {
    final char = String.fromCharCode(rune);
    var folded = table?[char] ?? char;
    if (folded.length != char.length) folded = char;
    final lower = folded.toLowerCase();
    out.write(lower.length == folded.length ? lower : folded);
  }
  return out.toString();
}

/// 交給後端的字形對照（「全部记录」也簡繁不分）：對照表裡換成的字出現在關鍵字裡的那幾組，「字 → 搜尋時當成的字」
/// 一對一對接在一起（例如「歷历曆历」）。沒有對照表、關鍵字沒有漢字時是空的。
String foldPairs(String query, Map<String, String>? map) {
  if (map == null || !han.hasMatch(query)) return '';
  final wanted = foldText(query, map).runes.toSet();
  final out = StringBuffer();
  for (final MapEntry(key: from, value: to) in map.entries) {
    if (from != to && from.runes.length == 1 && to.runes.length == 1 && wanted.contains(to.runes.first)) {
      out
        ..write(from)
        ..write(to);
    }
  }
  return out.toString();
}

/// [text] 裡 [query]（已正規化）出現的位置（UTF-16，不重疊，從前往後）。
List<(int, int)> findMatches(String text, String query) {
  if (query.isEmpty || text.length < query.length) return const [];
  final folded = foldText(text);
  final found = <(int, int)>[];
  for (var at = folded.indexOf(query); at != -1; at = folded.indexOf(query, at + query.length)) {
    found.add((at, at + query.length));
  }
  return found;
}

/// 畫面上一段可以搜尋的字：[key] 照它在畫面上的位置（一項、一步的某一塊）；[markdown] 時照 Markdown 畫出來的字算
/// （段落、清單、表格的格子、程式碼各自一段，見 ui/markdown.dart 的 markdownFindCount）。
typedef FindBlock = ({String key, String text, bool markdown});

FindBlock _plain(String key, String text) => (key: key, text: text, markdown: false);
FindBlock _markdown(String key, String text) => (key: key, text: text, markdown: true);

/// 錯誤提醒那一行的字（重試時接「· 重试 2/5」）。
String errorText(ErrorItem item) =>
    '${item.text}${item.attempt != null && item.max != null ? ' · 重试 ${item.attempt}/${item.max}' : ''}';

/// 斜杠命令那一顆膠囊的字。
String commandText(CommandItem item) {
  final args = item.args;
  return '${item.name}${args != null && args.isNotEmpty ? ' $args' : ''}';
}

/// 工具那一列的摘要：MCP 的摘要第一段是工具名稱（當成標籤），後面才是摘要。
String toolSummary(ToolStep step) =>
    step.name.startsWith('mcp__') ? step.summary.split(' · ').skip(1).join(' · ') : step.summary;

/// 工具展開後的兩塊：命令或參數（Bash 沒有另外的參數時是摘要）、結果。
String? toolDetail(ToolStep step) => step.detail ?? (step.name == 'Bash' ? step.summary : null);

/// 工具這次的改動（編輯、寫入）每一行的字，不含記號、接成一段（網頁端 Conversation.tsx 的 detailText 裡 diff 那一部分）：
/// 搜尋到裡面的字時那一步展開。
String diffText(List<Hunk>? diff) => [
  for (final hunk in diff ?? const <Hunk>[])
    for (final line in hunk.lines) line.isEmpty ? '' : line.substring(1),
].join('\n');

/// 改動裡的一行在對話內搜尋算哪一段（網頁端每一行的 `.diff-text` 各自是一段 data-find）。
String diffFindKey(ToolStep step, DiffRow row) => '${step.key}:diff:${row.key}';

/// 這些工具的結果或說明屬自然語言／結構化報告，適合以 Markdown 渲染；程式碼、終端與檔案搜尋維持等寬原文。
const _markdownTools = {'WebSearch', 'WebFetch', 'Agent', 'Task', 'ExitPlanMode', 'AskUserQuestion', 'Skill'};
const _codeTools = {
  'Bash',
  'BashOutput',
  'KillShell',
  'Read',
  'Edit',
  'MultiEdit',
  'Write',
  'NotebookEdit',
  'Grep',
  'Glob',
  'LS',
};
final _markdownPattern = RegExp(
  r'(^|\n)(#{1,6}\s+\S|[-*+]\s+\S|\d+\.\s+\S|```|>\s+\S)|\*\*[^*\n]+\*\*|\[[^\]\n]+\]\(https?://[^\s)]+\)',
);

/// 步驟的展開結果是否改用 Markdown 渲染（與搜尋計數共用同一套規則）。
bool stepOutputIsMarkdown(ToolStep step) {
  final result = step.result;
  if (result == null || !result.ok) return false;
  final text = result.text;
  if (text == null || text.isEmpty) return false;
  if (_markdownTools.contains(step.name)) return true;
  if (_codeTools.contains(step.name)) return false;
  return _markdownPattern.hasMatch(text);
}

/// 步驟完整說明是否含 Markdown 格式。
bool stepProseIsMarkdown(String text) => _markdownPattern.hasMatch(text);

/// 一步裡可以搜尋的幾段：思考的標題與內文；工具的說明、摘要、命令或參數、改動的每一行、結果；開子代理的那一步是卡片上的說明。
List<FindBlock> stepBlocks(Step step, {required bool agent}) {
  if (step is ThinkingStep) {
    final parts = splitThoughtHeaderAndBody(step);
    return [
      if (parts.headerStripped && parts.summary.isNotEmpty) _plain('${step.key}:t', parts.summary),
      if (parts.body.isNotEmpty) _markdown(step.key, parts.body),
    ];
  }
  if (step is! ToolStep) return const [];
  if (agent) return [_plain('${step.key}:s', step.summary)];
  final output = step.result?.text ?? '';
  return [
    _plain('${step.key}:d', step.description ?? ''),
    _plain('${step.key}:s', toolSummary(step)),
    _plain('${step.key}:c', toolDetail(step) ?? ''),
    for (final (index, hunk) in (step.result?.diff ?? const <Hunk>[]).indexed)
      for (final row in hunkRows(hunk, index)) _plain(diffFindKey(step, row), row.code),
    if (stepOutputIsMarkdown(step)) _markdown('${step.key}:r', output) else _plain('${step.key}:r', output),
  ];
}

/// 一項在畫面上可以搜尋的幾段字（照畫面上由上而下的順序）。[agentTools] 是開子代理的工具（畫成卡片）。
List<FindBlock> findBlocks(Item item, {required Set<String> agentTools}) => switch (item) {
  UserItem() => [_plain(item.key, item.text)],
  CommandItem() => [_plain(item.key, commandText(item))],
  OutputItem() => [_plain(item.key, item.text)],
  AssistantItem() => [_markdown(item.key, item.text)],
  PlanItem() => [_markdown(item.key, item.text)],
  ThoughtItem() => [_markdown(item.key, normalizeThoughtText(item.text, title: item.title))],
  StepsItem() => [
    for (final step in item.steps) ...stepBlocks(step, agent: step is ToolStep && agentTools.contains(step.name)),
  ],
  TurnItem() => [if (item.recap != null) _markdown('${item.key}:recap', item.recap!.text)],
  RecapItem() => [_markdown(item.key, item.text)],
  ErrorItem() => [_plain(item.key, errorText(item))],
  NoticeItem() => [_plain(item.key, item.text)],
  FallbackItem() => [_plain(item.key, fallbackText(item.from, item.to))],
  _ => const [],
};

/// 一處符合：在第幾個單位（清單的一列）、哪一段字的第幾處。
typedef FindHit = ({int unit, String block, int nth});

/// 一段字有幾處符合（Markdown 由 [markdownCount] 照畫出來的字數）。
int blockHits(FindBlock block, String query, int Function(String text, String query) markdownCount) =>
    block.markdown ? markdownCount(block.text, query) : findMatches(block.text, query).length;

/// 往更早（[step] 1）或更新（−1）的一處移動，到底就繞回另一端。[active] 從最新的一處算起（0 是最新的）。
int nextActive(int active, int step, int total) => total == 0 ? 0 : (active + step + total) % total;

// ── 「全部记录」（後端的搜尋索引，web/src/chatFind.ts 的 RemoteHit、RemoteResults）──

/// 「全部记录」的一處（後端 search.rs 的 Hit）：片段裡命中的字從第幾個字開始、有幾個字（Unicode 字元）；[offset] 是
/// 那一行在紀錄檔裡的位置，還沒讀進來時往前讀到那裡。
typedef RemoteHit = ({bool prompt, String snippet, int start, int length, int? at, String? uuid, int offset});

/// 「全部记录」的結果（後端 search.rs 的 SessionResults）：新的在前。[busy] 時後端的索引正在整理，這次沒有搜。
class RemoteResults {
  const RemoteResults({
    this.agentSessionId,
    this.hits = const [],
    this.total = 0,
    this.truncated = false,
    this.busy = false,
  });

  factory RemoteResults.fromJson(Map<String, dynamic> json) => RemoteResults(
    agentSessionId: json['agentSessionId'] as String?,
    hits: [
      for (final hit in (json['hits'] as List? ?? const []).cast<Map<String, dynamic>>())
        (
          prompt: hit['kind'] == 'prompt',
          snippet: hit['snippet'] as String? ?? '',
          start: (hit['start'] as num?)?.toInt() ?? 0,
          length: (hit['length'] as num?)?.toInt() ?? 0,
          at: (hit['at'] as num?)?.toInt(),
          uuid: hit['uuid'] as String?,
          offset: (hit['offset'] as num?)?.toInt() ?? 0,
        ),
    ],
    total: (json['total'] as num?)?.toInt() ?? 0,
    truncated: json['truncated'] == true,
    busy: json['busy'] == true,
  );

  final String? agentSessionId;
  final List<RemoteHit> hits;
  final int total;
  final bool truncated;
  final bool busy;
}

/// 片段切成命中前、命中、命中後三段（start、length 照 Unicode 字元算）。
(String, String, String) snippetParts(RemoteHit hit) {
  final chars = hit.snippet.runes.toList();
  String part(int from, int to) =>
      String.fromCharCodes(chars.sublist(from.clamp(0, chars.length), to.clamp(0, chars.length)));
  return (part(0, hit.start), part(hit.start, hit.start + hit.length), part(hit.start + hit.length, chars.length));
}

/// 「全部记录」清單裡往前或往後一處（[step] 1 是更早的；清單新的在前），沒選過時從最新或最早的開始。
int? nextHit(int? selected, int step, int count) {
  if (count == 0) return null;
  if (selected == null) return step == 1 ? 0 : count - 1;
  return (selected + step + count) % count;
}

/// 搜尋結果跳到對話裡的哪一項（web/src/jump.ts 的 jumpKey）：有 uuid 照 uuid 找；否則照時間找最接近的那一則提問或
/// 回覆。那一處在已經讀到的內容之前時是 'older'；找不到是 null。
String? jumpKey(List<Item> items, {String? uuid, int? at, required bool prompt}) {
  if (uuid != null) {
    for (final item in items) {
      final id = switch (item) {
        UserItem(:final uuid) => uuid,
        AssistantItem(:final uuid) => uuid,
        _ => null,
      };
      if (id == uuid) return item.key;
    }
  }
  if (at == null) return null;
  final timed = [
    for (final item in items)
      if (item.at != null) item,
  ];
  if (timed.isEmpty) return null;
  if (timed.first.at! > at + 2000) return 'older';
  Item? best;
  var gap = double.infinity;
  for (final item in timed) {
    if (prompt ? item is! UserItem : item is! AssistantItem) continue;
    final distance = (item.at! - at).abs().toDouble();
    if (distance < gap) {
      best = item;
      gap = distance;
    }
  }
  return best?.key;
}
