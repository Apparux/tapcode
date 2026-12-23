// Claude Code 的終端畫面：輸入框裡的字、提示列上的審批模式、/rewind 的訊息清單與動作選單的中文。
// 對應 web/src/cli/claude/screen.ts（逐行搬）。
import '../logic/cli_menu.dart';

// Claude Code 輸入框上下的分隔線。
final _rule = RegExp(r'^\s*[─━]{8,}\s*$');
final _caret = RegExp(r'^\s*❯(?:\s+(.*))?$');
final _number = RegExp(r'^\d{1,3}\.\s+');
final _continuation = RegExp(r'^ {1,2}');
// 真實終端的壓縮進度列（例如 `✢ Compacting conversation… (0s)`、`Auto-compacting…`），僅檢查畫面尾段活動區。
final _claudeCompacting = RegExp(
  r'(?:[✢✳✶✻✽·⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏⣷⣯⣟⡿⢿⣻⣽⣾]\s*Compacting\s+(?:conversation|context)|(?:^|\s)Auto-compacting(?:…|\.{3})|\bCompacting\s+conversation(?:…|\.{3})\s*\(\d)',
  caseSensitive: false,
);
final _claudeLimitLine = RegExp(
  r"(?:You['’]ve hit your [^\n]+limit[^\n]*|Usage limit reached[^\n]*|Rate limit (?:reached|exceeded)[^\n]*|Quota (?:reached|exceeded|exhausted)[^\n]*)",
  caseSensitive: false,
);

/// 判斷 Claude Code 終端尾段是否正顯示上下文壓縮進度列。
bool claudeCompacting(List<String> screen) {
  final tail = screen.length > 14 ? screen.sublist(screen.length - 14) : screen;
  return tail.any((raw) => _claudeCompacting.hasMatch(clean(raw)));
}

/// 擷取 Claude Code 終端尾段的限額提示文案（未寫入逐字稿或正在倒數重試時的兜底提示）。
String? claudeLimitNotice(List<String> screen) {
  final tail = screen.length > 24 ? screen.sublist(screen.length - 24) : screen;
  for (var index = tail.length - 1; index >= 0; index--) {
    final line = clean(tail[index]).trim();
    if (line.isEmpty || _rule.hasMatch(line)) continue;
    if (line.toLowerCase().contains('consumes usage limits faster')) continue;
    final match = _claudeLimitLine.firstMatch(line);
    if (match != null) return match.group(0)!.trim();
  }
  return null;
}

/// Claude Code 的 /rewind 訊息清單裡，游標所在的那一列（❯ 開頭）。清單沒有編號，不能用
/// `parseMenu`；輸入框（上面緊貼一條分隔線）不算。沒有清單時傳回 null。
({int row, String text})? rewindCursor(List<String> screen) {
  final lines = screen.map(clean).toList();
  for (var index = lines.length - 1; index >= 0; index--) {
    final text = _caret.firstMatch(lines[index])?[1]?.trim();
    if (text == null || text.isEmpty || (index > 0 && _rule.hasMatch(lines[index - 1]))) continue;
    return (row: index, text: text.replaceFirst(_number, ''));
  }
  return null;
}

/// Claude Code 輸入框裡的文字（❯ 那一行到下一條分隔線）；畫面上沒有輸入框時傳回 null。
String? promptInput(List<String> screen) {
  final lines = screen.map(clean).toList();
  for (var index = lines.length - 1; index > 0; index--) {
    final match = _caret.firstMatch(lines[index]);
    if (match == null || !_rule.hasMatch(lines[index - 1])) continue;
    final parts = [match[1] ?? ''];
    for (var next = index + 1; next < lines.length && !_rule.hasMatch(lines[next]); next++) {
      parts.add(lines[next].replaceFirst(_continuation, ''));
    }
    return parts.join('\n').trim();
  }
  return null;
}

// Claude Code 提示列上的審批模式（例如「⏸ manual mode on」「⏵⏵ accept edits on」）。
const _modeIndicators = [
  ('manual mode', 'default'),
  ('accept edits', 'acceptEdits'),
  ('plan mode', 'plan'),
  ('auto mode', 'auto'),
  ('bypass permissions', 'bypassPermissions'),
  ("don't ask", 'dontAsk'),
];
final _modeLine = RegExp(
  '^\\s*(?:⏸|⏵⏵?|▶▶?|⏩)[\\uFE0E\\uFE0F]?\\s*(${_modeIndicators.map((indicator) => indicator.$1.replaceAll("'", "['’]")).join('|')})\\b',
  caseSensitive: false,
);

/// 從 Claude Code 的提示列讀出目前的審批模式；讀不到時傳回 null。
String? footerMode(List<String> screen) {
  var checked = 0;
  for (var index = screen.length - 1; index >= 0 && checked < 8; index--) {
    final line = clean(screen[index]);
    if (blank(line)) continue;
    checked++;
    final match = _modeLine.firstMatch(line);
    if (match == null) continue;
    final text = match[1]!.toLowerCase().replaceFirst('’', "'");
    return _modeIndicators.where((indicator) => indicator.$1 == text).firstOrNull?.$2;
  }
  return null;
}

/// 選單的中文：/rewind 的動作（官方文件的選項名稱）。網頁端的 `MENU_TEXT`。
final claudeMenuText = MenuText(
  // 2.1.321 起對話中途換模型先確認（快取屬於原本的模型，換了要重讀整段歷史）。
  titles: [(RegExp(r'^Switch model\?$', caseSensitive: false), '切换模型？')],
  patterns: [(RegExp(r'^Yes, switch to (.+)$', caseSensitive: false), r'切换到 $1')],
  subtitles: [
    (
      RegExp(
        r'^Your next response will be slower and use more tokens\s+This conversation is cached for the current model\. Switching to (.+?) means the full history gets re-read\.$',
        caseSensitive: false,
      ),
      r'这段对话的缓存属于当前模型，切换到 $1 后会重新读取全部历史，下一次回复更慢、用量更多。',
    ),
  ],
  labels: const {
    'no, go back': '返回，不切换',
    'restore code and conversation': '恢复代码和对话',
    'restore conversation': '恢复对话',
    'restore code': '恢复代码',
    'summarize from here': '从这里开始总结',
    'summarize up to here': '总结到这里为止',
    'never mind': '算了',
  },
);
