// Codex 的終端畫面：輸入框裡的字、輸入框下面那一列的 /fast、/model 與 /permissions 選單怎麼選與它們的中文。
// 對應 web/src/cli/codex/screen.ts（逐行搬）。
import '../logic/cli_menu.dart';

// 真實終端的活動列；同時容忍窄終端將 `(Ns · esc to interrupt)` 折行至下一列，僅比對畫面尾段活動區避免誤判歷史文字。
final _compacting = RegExp(r'^[•◦]\s+Compacting context\s*\(\d[^)]*\besc\s+to interrupt\)', multiLine: true);
final _compactingTail = RegExp(r'^\s*[•◦⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏⣷⣯⣟⡿⢿⣻⣽⣾]\s+Compacting\s+context\b', caseSensitive: false);
final _codexLimitLine = RegExp(
  r"(?:You['’]ve hit your [^\n]*usage limit[^\n]*|Usage limit reached[^\n]*|Rate limit (?:reached|exceeded)[^\n]*|Too many requests[^\n]*|Quota (?:reached|exceeded|exhausted)[^\n]*)",
  caseSensitive: false,
);

bool codexCompacting(List<String> screen) {
  final cleaned = screen.map(clean).toList();
  if (_compacting.hasMatch(cleaned.join('\n'))) return true;
  final tail = cleaned.length > 12 ? cleaned.sublist(cleaned.length - 12) : cleaned;
  final joined = tail.join('\n');
  return tail.any(_compactingTail.hasMatch) && joined.toLowerCase().contains('esc to interrupt');
}

/// 擷取 Codex 終端尾段的限額提示文案。
String? codexLimitNotice(List<String> screen) {
  final tail = screen.length > 24 ? screen.sublist(screen.length - 24) : screen;
  for (var index = tail.length - 1; index >= 0; index--) {
    final line = clean(tail[index]).trim();
    if (line.isEmpty) continue;
    if (line.toLowerCase().contains('consumes usage limits faster')) continue;
    final match = _codexLimitLine.firstMatch(line);
    if (match != null) return match.group(0)!.trim();
  }
  return null;
}

/// Codex 的輸入框（最下面「› 」開頭的那一列）；後面是編號的是選單的游標列。
final _codexCaret = RegExp(r'^›(?:\s+(.*))?$');
final _numbered = RegExp(r'^\d{1,3}\.\s');
final _continuation = RegExp(r'^ {2}\S');

/// Codex 輸入框裡的文字（最下面「› 」開頭的那一列，接著縮排兩格的續行，到空白列為止）。沒有輸入時是
/// 灰色的提示（「Ask Codex to do anything」）；畫面上是選單（「› 1. …」）或沒有輸入框時傳回 null。
String? codexInput(List<String> screen) {
  final lines = screen.map(clean).toList();
  for (var index = lines.length - 1; index >= 0; index--) {
    final match = _codexCaret.firstMatch(lines[index]);
    if (match == null) continue;
    final first = match[1] ?? '';
    if (_numbered.hasMatch(first)) return null;
    final parts = [first];
    for (var next = index + 1; next < lines.length && _continuation.hasMatch(lines[next]); next++) {
      parts.add(lines[next].substring(2));
    }
    return parts.join('\n').trim();
  }
  return null;
}

// Codex 輸入框下面那一列：「GPT-6.1-Sol high Fast · /work/app」，/fast 開著時強度後面多一個速度；沒設定
// 推理強度時寫 default（「GPT-6.1-Sol default · …」）。
final _codexFooter = RegExp(
  r'\s(?:default|none|minimal|low|medium|high|xhigh|extra high|max|ultra)(\s+(?:fast|ultrafast))?$',
  caseSensitive: false,
);

/// 從 Codex 輸入框下面那一列讀出 /fast 開著沒有（它是切換、不收參數，送之前要先知道現在的狀態）。
/// 讀不到（開著選單、自訂了那一列）時傳回 null。
bool? codexFooterFast(List<String> screen) {
  var checked = 0;
  for (var index = screen.length - 1; index >= 0 && checked < 10; index--) {
    final line = clean(screen[index]).trim();
    if (line.isEmpty) continue;
    checked++;
    final match = _codexFooter.firstMatch(line.split(' · ').first);
    if (match != null) return match[1] != null;
  }
  return null;
}

/// 選單的中文（思考強度、權限這類「值」照 Codex 的英文，只翻標題、動作與導覽）。網頁端的 `MENU_TEXT`。
final codexMenuText = MenuText(
  titles: [
    (RegExp(r'^Select Model and Effort$', caseSensitive: false), '选择模型与思考强度'),
    (RegExp(r'^Select Reasoning Level for (.+)$', caseSensitive: false), r'选择 $1 的思考强度'),
    (RegExp(r'^Advanced Reasoning$', caseSensitive: false), '更高的思考强度'),
    (RegExp(r'^Update Model Permissions$', caseSensitive: false), '审批模式'),
    (RegExp(r'^Enable full access\?$', caseSensitive: false), '开启 Full access？'),
  ],
  labels: const {'all models': '所有模型', 'more reasoning…': '更多思考强度…', 'yes, continue anyway': '确认开启'},
);

// Codex 推理強度選單的名稱 → 紀錄裡的強度值。
const _efforts = <String, String>{
  'none': 'none',
  'minimal': 'minimal',
  'low': 'low',
  'medium': 'medium',
  'high': 'high',
  'extra high': 'xhigh',
  'max': 'max',
  'ultra': 'ultra',
};

/// 推理強度選單上的名稱對應的強度值；不認得的傳回 null。網頁端的 `effortOf`。
String? codexEffortOf(String label) => _efforts[label.toLowerCase()];

final _modelMenu = RegExp('^select model', caseSensitive: false);
final _reasoningMenu = RegExp('^(select reasoning level|advanced reasoning)', caseSensitive: false);
final _moreReasoning = RegExp('^more reasoning', caseSensitive: false);

/// 替使用者把 Codex 的推理強度換成 `effort` 時，/model 的這一層要選哪一項：模型選單選現在用的那個
/// （CLI 標了 current），推理強度選單選那一級，這一層沒有就先進「More reasoning…」。認不得這一層、
/// 或找不到要選的項目時傳回 null，交給使用者自己選。
MenuItem? codexEffortPick(CliMenu menu, String effort) {
  if (_modelMenu.hasMatch(menu.title)) return menu.items.where((item) => item.current).firstOrNull;
  if (!_reasoningMenu.hasMatch(menu.title)) return null;
  return menu.items.where((item) => codexEffortOf(item.label) == effort).firstOrNull ??
      menu.items.where((item) => _moreReasoning.hasMatch(item.label)).firstOrNull;
}

final _allModels = RegExp(r'^all models$', caseSensitive: false);
final _spaces = RegExp(r'\s+');

bool _sameName(String a, String b) =>
    a.replaceAll(_spaces, ' ').trim().toLowerCase() == b.replaceAll(_spaces, ' ').trim().toLowerCase();

/// 替使用者把 Codex 的模型換成 `name`（模型清單裡的名稱，跟 /model 選單上的一樣）時，/model 的這一層要選
/// 哪一項：模型選單選那個模型（這一層沒有就先進「All models」）；接著的推理強度選單選 `effort`（這一層
/// 沒有就進「More reasoning…」），沒指定或新模型不支援時選 CLI 標了預設的那一級。認不得這一層、或找不到
/// 要選的項目時傳回 null，交給使用者自己選。
MenuItem? codexModelPick(CliMenu menu, String name, [String? effort]) {
  if (_modelMenu.hasMatch(menu.title)) {
    return menu.items.where((item) => _sameName(item.label, name)).firstOrNull ??
        menu.items.where((item) => _allModels.hasMatch(item.label)).firstOrNull;
  }
  if (!_reasoningMenu.hasMatch(menu.title)) return null;
  // 網頁端用 `effort ?` 判斷有沒有指定：空字串也算沒指定。
  final wanted = effort != null && effort.isNotEmpty;
  final level = wanted ? menu.items.where((item) => codexEffortOf(item.label) == effort).firstOrNull : null;
  if (level != null) return level;
  // 要的那一級在下一層（Max、Ultra）：先進「More reasoning…」；已經在下一層還找不到就選預設。
  final more = wanted ? menu.items.where((item) => _moreReasoning.hasMatch(item.label)).firstOrNull : null;
  return more ?? menu.items.where((item) => item.isDefault).firstOrNull;
}

final _fullAccessConfirm = RegExp('^enable full access', caseSensitive: false);
final _yes = RegExp(r'^yes\b', caseSensitive: false);

/// 替使用者把 Codex 的權限換成 `label`（/permissions 選單上的名稱，不分大小寫）時要選哪一項。換成
/// Full access 時 Codex 再問一次（「Enable full access?」），使用者已在 Tap-Code 的選單裡確認過，選
/// 「Yes, continue anyway」。找不到時傳回 null，交給使用者自己選。
MenuItem? codexPermissionPick(CliMenu menu, String label) {
  final item = menu.items.where((entry) => _sameName(entry.label, label)).firstOrNull;
  if (item != null) return item;
  if (_fullAccessConfirm.hasMatch(menu.title) && _sameName(label, 'full access')) {
    return menu.items.where((entry) => _yes.hasMatch(entry.label)).firstOrNull;
  }
  return null;
}

/// Codex 的推理強度選單（「Select Reasoning Level for …」「Advanced Reasoning」）畫成像素滑桿：認得的
/// 強度排在滑桿上（照選單的順序，由弱到強），其他的（「More reasoning…」）照舊列在下面。不是這種
/// 選單、或認得的不到兩項時傳回 null。
({List<MenuItem> levels, List<MenuItem> others})? reasoningLevels(CliMenu menu) {
  if (!_reasoningMenu.hasMatch(menu.title)) return null;
  final levels = menu.items.where((item) => codexEffortOf(item.label) != null).toList();
  if (levels.length < 2) return null;
  return (levels: levels, others: menu.items.where((item) => codexEffortOf(item.label) == null).toList());
}
