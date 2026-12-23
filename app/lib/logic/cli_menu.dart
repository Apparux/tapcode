// 從終端畫面讀出 CLI 自己的選擇選單（Codex 的 /model、/permissions，Claude Code 的 /model…），
// 讓對話視圖用原生面板列出選項；點選時再照常按 CLI 的方向鍵與回車，不另外改設定。
// 對應 web/src/cliMenu.ts（逐行搬），MenuStep 搬自 web/src/useCliMenu.ts。
//
// 兩個 CLI 的選單都是一列一個選項：「› 1. 名稱  說明」，游標所在的那列前面有 › 或 ❯，
// 說明太長時換行並縮排到說明欄；選單上方是標題，下方是按鍵提示（「enter select · esc back」）。
//
// 正規表示式：Dart 的 RegExp 照 ECMAScript 的語法與意義（`\s`、`\b`、`.` 跟網頁端沒加 u 旗標時一樣），
// 字串長度與索引都是 UTF-16 單位，跟 JS 相同。JS 的 `replace` 會展開替換字串裡的 `$1`，Dart 不會，
// 見下面的 [_substitute]。

/// 選單的一項。
class MenuItem {
  MenuItem({
    required this.number,
    required this.label,
    required this.description,
    required this.selected,
    required this.current,
    required this.isDefault,
    this.checked,
    this.writeIn = false,
  });

  /// CLI 顯示的編號，從 1 起算。
  final int number;
  final String label;

  /// 說明；續行接在後面（讀選單時會改，所以不是 final）。
  String description;

  /// 游標目前在這一項。
  final bool selected;

  /// CLI 標成目前使用中（「(current)」或「✔」）。
  final bool current;

  /// CLI 標成預設值（「(default)」）。
  final bool isDefault;

  /// 多選題的勾選狀態：`null` 表示非多選勾選項，`true` 為 `[x]`，`false` 為 `[ ]`。
  final bool? checked;

  /// 選中後進入自由文字輸入的項目（例如 Antigravity 的 `Write-in...`）。
  final bool writeIn;

  @override
  String toString() =>
      'MenuItem($number. $label${selected ? ' selected' : ''}${current ? ' current' : ''}${isDefault ? ' default' : ''}${checked == null ? '' : (checked! ? ' [x]' : ' [ ]')}${writeIn ? ' writeIn' : ''})';
}

/// 原生互動選單的語意種類：一般選單、權限審批、或提問。
enum MenuKind { menu, approval, question }

class CliMenu {
  const CliMenu({
    required this.title,
    required this.subtitle,
    required this.items,
    required this.notes,
    required this.hint,
    required this.sessionOnly,
    this.detail,
    this.detailKind,
    this.kind = MenuKind.menu,
    this.multiSelect = false,
    this.skippable = false,
    this.textInput = false,
  });

  final String title;
  final String subtitle;
  final List<MenuItem> items;

  /// 選項與按鍵提示之間的說明，例如 Claude Code 模型選單的思考強度列。
  final List<String> notes;

  /// 按鍵提示，例如「enter select · esc back」。
  final String hint;

  /// 提示裡有「s session」：按 s 只套用到這個會話，不改成預設值。
  final bool sessionOnly;

  /// 權限審批請求的命令或目標內容（獨立畫在程式碼／文字框中）。
  final String? detail;

  /// `detail` 的顯示種類（`'command'`、`'diff'`、`'text'` 等）。
  final String? detailKind;

  /// 選單種類，供等待卡片決定標題與配色。
  final MenuKind kind;

  /// 多選提問：空白鍵切換勾選，回車提交全部已選項。
  final bool multiSelect;

  /// 提示列允許按 Esc 跳過（例如 `esc Skip`）。
  final bool skippable;

  /// 目前處於自由文字回答輸入模式（例如 Antigravity 選擇 `Write-in...` 後的 `Your answer:`）。
  final bool textInput;
}

/// 已經選過的一層：那一層選單的標題與選中的項目。對應 web/src/useCliMenu.ts 的 MenuStep。
class MenuStep {
  const MenuStep({required this.title, required this.label});

  final String title;
  final String label;
}

// 選項列：可能有捲動指示（↑↓）、游標（› 或 ❯），接著是「編號. 名稱」。
final _item = RegExp(r'^\s*(?:[↑↓]\s*)?(?:([›❯])\s*)?(\d{1,2})\.\s+(\S.*)$');
final _separator = RegExp(r'^[\s─━═▔▁╌┄-]+$');
final _edges = RegExp(r'^[\s│┃║]+|[\s│┃║]+$');
final _rules = RegExp(r'^[\s─━═▔▁╌┄-]+|[\s─━═▔▁╌┄-]+$');
final _trailing = RegExp(r'\s+$');
final _edgeChar = RegExp('[│┃║]');
final _columns = RegExp(r'\s{2,}');
final _currentMark = RegExp(r'\s*(?:\(current\)|[✔✓])$', caseSensitive: false);
final _defaultMark = RegExp(r'\s*\(default\)$', caseSensitive: false);
final _cursor = RegExp(r'[›❯]\s*\d{1,2}\.\s+\S');
final _keys = RegExp(r'\b(enter|esc)\b', caseSensitive: false);
final _sessionKey = RegExp(r'\bs\b\s+(?:to\s+use\s+)?(?:this\s+)?session\b', caseSensitive: false);

int _indent(String line) => line.length - line.trimLeft().length;
bool blank(String line) => line.trim().isEmpty;

/// 去掉方框的左右邊線與行尾空白。
String clean(String line) => line
    .replaceFirst(_trailing, '')
    .replaceAllMapped(
      _edges,
      // 只去掉邊線字元，保留左側縮排的寬度，續行判斷才準。
      (edge) => edge.start == 0 ? edge[0]!.replaceAll(_edgeChar, ' ') : '',
    );

/// 一列選項讀出來的樣子：說明（`text`）還沒接續行，`column` 是名稱開始的欄位。
typedef _ParsedItem = ({
  int number,
  String label,
  String text,
  bool selected,
  bool current,
  bool isDefault,
  int column,
});

_ParsedItem? _parseItem(String line) {
  final match = _item.firstMatch(line);
  if (match == null) return null;
  final marker = match[1];
  final digits = match[2]!;
  var text = match[3]!;
  // 名稱與說明之間至少隔兩個空白；說明可能還有好幾欄。
  final parts = text.split(_columns);
  final head = parts.first;
  final columns = parts.skip(1);
  var label = head;
  var current = false;
  var isDefault = false;
  for (var changed = true; changed;) {
    changed = false;
    final stripped = label.replaceFirst(_currentMark, '');
    if (stripped != label) {
      label = stripped;
      current = true;
      changed = true;
    }
    final plain = label.replaceFirst(_defaultMark, '');
    if (plain != label) {
      label = plain;
      isDefault = true;
      changed = true;
    }
  }
  text = columns.join(' ').trim();
  return (
    number: int.parse(digits),
    label: label.trim(),
    text: text,
    selected: marker != null,
    current: current,
    isDefault: isDefault,
    // 名稱開始的欄位：比它縮排更深的下一行是說明的續行。
    column: line.length - match[3]!.length,
  );
}

/// 從畫面找出最下面的一組選單。選項編號要連續、恰好一項有游標，否則視為沒有選單
/// （對話裡的編號清單沒有游標，不會被當成選單）。
CliMenu? parseMenu(List<String> screen) {
  final lines = screen.map(clean).toList();
  final plain = _readMenu(lines);
  // 蓋在別的內容上面的選單（Codex 0.166 開 Full access 的確認浮在對話上面）：左邊露出底下的字，標題讀成
  // 別的、選項認不出來，背景替你選的流程就停在那裡。從游標那一欄起重讀一次；選單本身的各列在那一欄都是
  // 空白（標題、選項比游標縮排更深）才採用，標題在游標左邊的選單照原本讀的。
  final at = _cursorColumn(lines);
  if (at > 0) {
    final cropped = _readMenu([for (final line in lines) line.length > at ? line.substring(at) : '']);
    if (cropped != null) {
      var covered = true;
      for (var index = cropped.top; index <= cropped.bottom && index < lines.length; index++) {
        final line = lines[index];
        // 網頁端的 `!line[at]?.trim()`：那一欄沒有字或是空白。
        if (index != cropped.cursor && at < line.length && line[at].trim().isNotEmpty) {
          covered = false;
          break;
        }
      }
      if (covered) return cropped.menu;
    }
  }
  return plain?.menu;
}

/// 最下面那個游標（› 或 ❯ 接著編號）在哪一欄；沒有時是 -1。左邊可能還有底下露出來的字。
int _cursorColumn(List<String> lines) {
  for (var index = lines.length - 1; index >= 0; index--) {
    final match = _cursor.firstMatch(lines[index]);
    if (match != null) return match.start;
  }
  return -1;
}

/// 讀一組選單，連同它佔的列：標題（沒有時是第一個選項）到按鍵提示，與游標所在的那一列。
({CliMenu menu, int top, int bottom, int cursor})? _readMenu(List<String> lines) {
  var last = -1;
  for (var index = lines.length - 1; index >= 0; index--) {
    if (_item.hasMatch(lines[index])) {
      last = index;
      break;
    }
  }
  if (last < 0) return null;

  // 往上收集同一組的選項與續行，遇到空行或縮排不夠深的文字（標題）就停。
  var first = last;
  var column = _parseItem(lines[last])!.column;
  for (var index = last - 1; index >= 0; index--) {
    final line = lines[index];
    final item = _parseItem(line);
    if (item != null) {
      first = index;
      column = item.column;
      continue;
    }
    if (blank(line) || _indent(line) < column) break;
  }
  // 最上面那列若是續行（不是選項），從第一個選項開始。
  while (first < last && !_item.hasMatch(lines[first])) {
    first++;
  }

  final items = <MenuItem>[];
  var end = last;
  var selected = -1;
  for (var index = first; index < lines.length; index++) {
    final line = lines[index];
    final item = _parseItem(line);
    if (item != null && index <= last) {
      items.add(
        MenuItem(
          number: item.number,
          label: item.label,
          description: item.text,
          selected: item.selected,
          current: item.current,
          isDefault: item.isDefault,
        ),
      );
      if (item.selected) selected = index;
      end = index;
      continue;
    }
    final owner = items.lastOrNull;
    if (owner == null || blank(line) || _indent(line) < column) break;
    owner.description = [owner.description, line.trim()].where((part) => part.isNotEmpty).join(' ');
    end = index;
  }

  if (items.isEmpty || items.where((item) => item.selected).length != 1) return null;
  for (var index = 1; index < items.length; index++) {
    if (items[index].number != items[index - 1].number + 1) return null;
  }

  // 標題：選項上方的那一段文字（最多十二行：Codex 0.166 開 Full access 的確認有四行說明，手機這種窄的
  // 終端折成八行），第一行是標題，其餘是副標。標題區的每一行縮排相同；縮排不同的是別的內容（剛送出的
  // 命令、上一個畫面留下的提示列），到那裡為止。
  final header = <String>[];
  var cursor = first - 1;
  for (var gaps = 0; cursor >= 0 && blank(lines[cursor]) && gaps < 3; gaps++) {
    cursor--;
  }
  final margin = cursor >= 0 ? _indent(lines[cursor]) : 0;
  for (; cursor >= 0 && header.length < 12; cursor--) {
    final line = lines[cursor];
    if (blank(line) || _separator.hasMatch(line) || _indent(line) != margin) break;
    header.insert(0, line.trim());
  }
  // 標題與說明之間隔著空行（Claude Code 2.1.321 換模型的確認：標題、副標，空一行，再一段說明）：上面還有
  // 同樣縮排的幾段、再上面是分隔線時，整塊都是標題區，最上面那一行才是標題。沒有分隔線圍住的不接（上面可能
  // 是對話的內容）。
  if (header.isNotEmpty && cursor >= 0 && blank(lines[cursor])) {
    final above = <String>[];
    var scan = cursor;
    var gaps = 0;
    for (; scan >= 0 && header.length + above.length < 12; scan--) {
      final line = lines[scan];
      if (_separator.hasMatch(line)) break;
      if (blank(line)) {
        if (++gaps > 2) break;
        continue;
      }
      if (_indent(line) != margin) break;
      gaps = 0;
      above.insert(0, line.trim());
    }
    if (above.isNotEmpty && scan >= 0 && _separator.hasMatch(lines[scan])) {
      header.insertAll(0, above);
      cursor = scan;
    }
  }

  // 按鍵提示：選項下方第一行提到 enter 或 esc 的文字；中間的是說明。
  final notes = <String>[];
  var hint = '';
  var bottom = end;
  for (var index = end + 1, seen = 0; index < lines.length && seen < 5; index++) {
    final line = lines[index].replaceAll(_rules, '').trim();
    if (line.isEmpty) continue;
    seen++;
    if (_keys.hasMatch(line)) {
      hint = line;
      bottom = index;
      break;
    }
    notes.add(line);
  }

  return (
    menu: CliMenu(
      title: header.firstOrNull ?? '',
      subtitle: header.skip(1).join(' '),
      items: items,
      notes: hint.isNotEmpty ? notes : const [],
      hint: hint,
      sessionOnly: _sessionKey.hasMatch(hint),
    ),
    top: header.isNotEmpty ? cursor + 1 : first,
    bottom: bottom,
    cursor: selected,
  );
}

final _spaces = RegExp(r'\s+');
final _ellipsis = RegExp(r'\s*(?:…|\.\.\.)$');

String _squash(String text) => text.replaceAll(_spaces, ' ').trim();

/// /rewind 清單的一列是不是這則提問。CLI 只顯示開頭一段：太長時截斷加「…」，多行的
/// 可能只有第一行，右邊可能還有別的欄位（例如「No code restore」）。
bool showsPrompt(String row, String prompt) {
  final full = _squash(prompt);
  final first = _squash(prompt.split('\n').first);
  if (full.isEmpty) return false;
  return row.split(_columns).any((column) {
    final shown = _squash(column);
    if (shown.isEmpty) return false;
    if (shown == full || shown == first) return true;
    final stem = shown.replaceFirst(_ellipsis, '');
    final cut = stem != shown || shown.length >= 20;
    return cut && stem.length >= (full.length < 4 ? full.length : 4) && full.startsWith(stem);
  });
}

/// 兩則提問的文字一樣（/rewind 清單裡分不出來）。
bool samePrompt(String a, String b) => _squash(a) == _squash(b);

/// 選單的身分：標題加上各項名稱與是否為自由輸入模式。游標移動或「目前」標記改變不算換了選單。
String menuKey(CliMenu menu) =>
    '${menu.textInput ? 'input:' : ''}${menu.title}\n${menu.items.map((item) => '${item.number}.${item.label}').join('\n')}';

MenuItem? selectedItem(CliMenu? menu) => menu?.items.where((item) => item.selected).firstOrNull;

/// 選單文字的中文：標題（可以帶參數）與選項名稱。其他文字（模型名稱、說明）照 CLI 原樣顯示。
/// 替換字串照 JS 的寫法：`$1` 是第一個括號抓到的字。
class MenuText {
  const MenuText({required this.titles, required this.labels, this.patterns = const [], this.subtitles = const []});

  final List<(RegExp, String)> titles;

  /// 鍵是小寫的選項名稱。
  final Map<String, String> labels;

  /// 帶參數的選項名稱（「Yes, switch to Fable 5.2」）。
  final List<(RegExp, String)> patterns;

  /// 認得的副標（確認的說明）；認不得的照 CLI 原樣顯示。
  final List<(RegExp, String)> subtitles;
}

/// 每個 CLI 都有的幾個；各 CLI 自己的在它的適配器（`Cli.menuText`）。
final _common = MenuText(
  titles: [(RegExp(r'^Select Model$', caseSensitive: false), '选择模型')],
  labels: const {'cancel': '取消'},
);

final _reference = RegExp(r'\$(\$|&|\d\d?)');

/// JS 的 `String.prototype.replace` 對替換字串的展開：`$1`–`$99` 是括號抓到的字（沒抓到的是空字串），
/// `$&` 是整段，`$$` 是一個 `$`。沒有那個編號的括號時照原樣留著（跟 JS 一樣）。
String _substitute(Match match, String template) => template.replaceAllMapped(_reference, (reference) {
  final token = reference[1]!;
  if (token == r'$') return r'$';
  if (token == '&') return match[0]!;
  final number = int.parse(token);
  if (number >= 1 && number <= match.groupCount) return match[number] ?? '';
  // 兩位數沒有那個括號時，JS 退回一位數加後面那個數字。
  if (token.length == 2) {
    final single = int.parse(token[0]);
    if (single >= 1 && single <= match.groupCount) return '${match[single] ?? ''}${token[1]}';
  }
  return reference[0]!;
});

String _replace(String text, RegExp pattern, String template) =>
    text.replaceFirstMapped(pattern, (match) => _substitute(match, template));

String menuTitle(String title, [MenuText? own]) {
  for (final (pattern, text) in [...?own?.titles, ..._common.titles]) {
    if (pattern.hasMatch(title)) return _replace(title, pattern, text);
  }
  return title;
}

String menuLabel(String label, [MenuText? own]) {
  final key = label.toLowerCase();
  final exact = own?.labels[key] ?? _common.labels[key];
  if (exact != null && exact.isNotEmpty) return exact;
  for (final (pattern, text) in own?.patterns ?? const <(RegExp, String)>[]) {
    if (pattern.hasMatch(label)) return _replace(label, pattern, text);
  }
  return label;
}

/// 副標的中文：認得的整句換掉，其他照 CLI 原樣。
String menuSubtitle(String subtitle, [MenuText? own]) {
  for (final (pattern, text) in own?.subtitles ?? const <(RegExp, String)>[]) {
    if (pattern.hasMatch(subtitle)) return _replace(subtitle, pattern, text);
  }
  return subtitle;
}
