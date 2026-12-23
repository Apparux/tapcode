// 官方 Antigravity CLI 1.5.17 / 1.5.18 的終端畫面解析：
// - Switch Model：搜尋列、無編號的模型與 ASCII > 游標。
// - 權限審批面板（Command / Pending edit / Create file / File access / Tool / MCP / Web / Plan / Artifact）與提問面板
//   （單選、多選 [ ]/[x]、Write-in... 及其自由文字輸入狀態 Your answer:），支援窄終端零縮排折行與長 diff 無分隔線畫面。
// - 無編號選擇面板（資料夾信任、Permission Config Editor 等明確帶 ↑/↓ Navigate 與 enter 提示的面板），嚴格排除斜杠補全。
// - 底部提示列執行模式：右側顯示 accept-edits / auto / plan · <Model>，上方橫幅顯示 Accept-edits / Auto / Plan mode。
import '../logic/cli_menu.dart';

final _agyEffortSuffix = RegExp(r'\s*\((?:minimal|low|medium|high|xhigh|max)\)$', caseSensitive: false);
final _agyContextSuffix = RegExp(r'(?:\s*·\s*1m|\s*\(1m\s+context\)|\[1m\])$', caseSensitive: false);
final _agySlugEffortSuffix = RegExp(r'-(extra-low|minimal|low|medium|high|xhigh|max)$', caseSensitive: false);
final _claudeShortPrefix = RegExp(r'^(opus|sonnet|haiku|fable)(?:-|$)');
final _claudeVersionSlug = RegExp(
  r'^claude-(opus|sonnet|haiku|fable)-(\d{1,2})-(\d{1,2})(?:-(?:\d{8}|v\d+[:.]\d+|thinking))*$',
);
final _geminiDotSlug = RegExp(r'^gemini-(\d{1,2})-(\d{1,2})-(flash|pro)\b');
final _gemini4Codename = RegExp(r'^gemini-4-([a-z][a-z0-9-]*)$');

String agyModelFamily(String label) => label.replaceFirst(_agyEffortSuffix, '').trim();

/// 將 OAuth 顯示名稱（如 `Gemini Carbon (Medium)`、`Claude Opus 5.5 (High)`、`Orchestrator (Neon)`）、
/// Gemini API／內建清單標籤（如 `Gemini 4 Carbon (Medium)`）、紀錄內部代號（如 `gemini-4-carbon-medium`、
/// `claude-opus-5-5-high`）與縮短模型名（如 `Opus 5.5`）正規化為同一家族鍵值，供模型選單合併與強度配對。
String agyFamilyKey(String raw, {String? resolved}) {
  if (resolved != null && resolved.trim().isNotEmpty) {
    final resolvedKey = _normalizeAgyFamily(resolved);
    if (resolvedKey.isNotEmpty) return resolvedKey;
  }
  return _normalizeAgyFamily(raw);
}

String _normalizeAgyFamily(String input) {
  var s = input.trim();
  if (s.isEmpty) return '';
  s = s.replaceFirst(_agyContextSuffix, '').trim();
  s = s.replaceFirst(_agyEffortSuffix, '').trim();
  if (!s.contains(' ')) {
    final slash = s.lastIndexOf('/');
    if (slash >= 0) s = s.substring(slash + 1);
    final lowerSlug = s.toLowerCase();
    for (final prefix in const ['claude-', 'gemini-', 'gpt-']) {
      final dotAt = lowerSlug.indexOf('.$prefix');
      if (dotAt >= 0) {
        s = s.substring(dotAt + 1);
        break;
      }
    }
    s = s.replaceFirst(_agySlugEffortSuffix, '');
  }
  final lower = s.toLowerCase();
  if (lower == 'orchestrator (neon)' || lower == 'gemini-pro-orchestrator-neon' || lower == 'orchestrator-neon') {
    return 'orchestrator-neon';
  }
  if (lower == 'orchestrator (carbon)' ||
      lower == 'gemini-pro-orchestrator' ||
      lower == 'gemini-pro-orchestrator-carbon' ||
      lower == 'orchestrator-carbon') {
    return 'orchestrator-carbon';
  }
  var key = lower.replaceAll(RegExp(r'[\s_]+'), '-');
  if (_claudeShortPrefix.hasMatch(key)) {
    key = 'claude-$key';
  }
  final claudeMatch = _claudeVersionSlug.firstMatch(key);
  if (claudeMatch != null) {
    return 'claude-${claudeMatch[1]}-${claudeMatch[2]}.${claudeMatch[3]}';
  }
  key = key.replaceFirstMapped(_geminiDotSlug, (m) => 'gemini-${m[1]}.${m[2]}-${m[3]}');
  final g4 = _gemini4Codename.firstMatch(key);
  if (g4 != null) {
    return 'gemini-${g4[1]}';
  }
  return key;
}

final _rule = RegExp(r'^\s*[─━═-]{8,}\s*$');
final _numbered = RegExp(r'^\s*(?:([>›❯])\s*)?(\d{1,2})\.\s+(\S.*)$');
final _checkbox = RegExp(r'^\[([ xX])\]\s+(.+)$');
final _writeInLabel = RegExp(r'^write-in(?:\.\.\.|…)?$', caseSensitive: false);
final _promptHint = RegExp(
  r'(?:↑/↓\s*navigate|\b(?:navigate|select|confirm|amend|cancel|skip|submit|toggle|full diff)\b|\benter\b|\besc\b)',
  caseSensitive: false,
);
final _navHint = RegExp(r'(?:↑/↓|navigate)', caseSensitive: false);
final _skipHint = RegExp(r'\besc\s+skip\b', caseSensitive: false);
final _multiHint = RegExp(r'\bspace\s+toggle\b', caseSensitive: false);
final _footerShortcuts = RegExp(r'\?\s*for shortcuts', caseSensitive: false);
final _modePrefix = RegExp(r'(?:^|\s|\x08)(accept-edits|auto|plan)\s*·', caseSensitive: false);
final _modeBanner = RegExp(r'^\s*(?:>\s*)?(accept-edits|auto|plan)\s+mode\b', caseSensitive: false);
final _questionHeader = RegExp(r'^Question\s+\d+/\d+\s*:', caseSensitive: false);
final _transcriptMarker = RegExp(r'^\s*[●○⣷⣯⣟⡿⢿⣻⣽⣾✓✗⚠]\s');
final _diffLine = RegExp(r'^\s*(?:\d+\s+[+-]\s|@@\s|…\s+\d+\s+more\s+lines\b)');
final _fileHeader = RegExp(r'\s[+-]\d+(?:\s+[+-]\d+)?\s*$');
final _autoApproveTip = RegExp(r'^shift\+tab\s+to\s+auto-approve\b', caseSensitive: false);
// Antigravity 終端活動列的上下文壓縮與限額提示（僅比對尾段活動區，避免把歷史訊息正文誤判為進行中）。
final _agyCompacting = RegExp(
  r'(?:[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏⣷⣯⣟⡿⢿⣻⣽⣾•◦]\s*(?:Compacting\s+(?:conversation|context)|Summarizing\s+(?:conversation|context))|\bCompacting\s+conversation(?:\.{3}|…))',
  caseSensitive: false,
);
final _agyLimitLine = RegExp(
  r'(?:(?:Individual|Third-party|Model|Daily|Weekly|Monthly)\s+quota\s+(?:reached|exhausted|exceeded)[^\n]*|Quota\s+(?:reached|exhausted|exceeded)[^\n]*|RESOURCE_EXHAUSTED[^\n]*|exhausted\s+your\s+capacity[^\n]*|Rate\s+limit\s+(?:exceeded|reached)[^\n]*|Usage\s+limit\s+reached[^\n]*|Error\s+429\b[^\n]*)',
  caseSensitive: false,
);
final _agyNewActivity = RegExp(r'^[●○▸⣷⣯⣟⡿⢿⣻⣽⣾⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]\s');
final _agyUserInputLine = RegExp(r'^>\s+\S');
final _agyIgnorableTail = RegExp(
  r'^(?:Error ID:|└\s*Tip:|>\s*$|esc\s+to\s+cancel|\?\s*for\s+shortcuts|(?:accept-edits|auto|plan)\s*·)',
  caseSensitive: false,
);

/// 判斷 Antigravity 終端尾段是否正顯示上下文壓縮進度列。
bool agyCompacting(List<String> screen) {
  final tail = screen.length > 14 ? screen.sublist(screen.length - 14) : screen;
  return tail.any((raw) => _agyCompacting.hasMatch(clean(raw)));
}

/// 擷取 Antigravity 終端尾段的限額錯誤列（未寫入逐字稿時的對話模式兜底提示）。
/// 支援實戰中的 `Individual quota reached`／`Third-party quota reached` 與窄終端折行續接，
/// 並在新一輪使用者提問或工具活動出現後自動停止顯示過期歷史限額。
String? agyLimitNotice(List<String> screen) {
  final tail = screen.length > 28 ? screen.sublist(screen.length - 28) : screen;
  for (var index = tail.length - 1; index >= 0; index--) {
    final line = clean(tail[index]).trim();
    if (line.isEmpty || _rule.hasMatch(line)) continue;
    final lower = line.toLowerCase();
    // 排除一般面板的額度條標題或快速模式說明，避免誤報。
    if (lower.contains('quota available') ||
        lower.contains('starter quota') ||
        lower.contains('consumes usage limits faster')) {
      continue;
    }
    final match = _agyLimitLine.firstMatch(line);
    if (match != null) {
      final parts = <String>[match.group(0)!.trim()];
      // 若窄終端折行未經 isWrapped 串接，向後合併最多兩行續行以保留「Resets in ...」倒數時間。
      for (var next = index + 1; next < tail.length && parts.length < 3; next++) {
        final cont = clean(tail[next]).trim();
        if (cont.isEmpty ||
            _rule.hasMatch(cont) ||
            _agyIgnorableTail.hasMatch(cont) ||
            _agyNewActivity.hasMatch(cont) ||
            _agyUserInputLine.hasMatch(cont) ||
            cont.startsWith('⚠')) {
          break;
        }
        parts.add(cont);
      }
      return parts.join(' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    }
    // 限額之後已出現新一輪提問或模型思考／工具步驟，代表該限額已屬過去，不再殘留提示。
    if (_agyNewActivity.hasMatch(line) || _agyUserInputLine.hasMatch(line)) {
      return null;
    }
  }
  return null;
}

const _knownCategories = {
  'command',
  'pending edit',
  'create file',
  'file access',
  'file',
  'edit',
  'tool',
  'mcp',
  'web',
  'url',
  'permission',
  'sandbox',
  'plan',
  'artifact',
  'artifact review',
  'question',
};

const _approvalCategories = {
  'command',
  'pending edit',
  'create file',
  'file access',
  'file',
  'edit',
  'tool',
  'mcp',
  'web',
  'url',
  'permission',
  'sandbox',
  'plan',
  'artifact',
  'artifact review',
};

/// 解析 Antigravity 原生選單：依序辨識模型搜尋、自由輸入回答、編號審批／提問面板，以及無編號選擇面板。
CliMenu? agyMenu(List<String> lines) =>
    _switchModelMenu(lines) ?? _writeInMenu(lines) ?? _promptMenu(lines) ?? _unnumberedMenu(lines);

CliMenu? _switchModelMenu(List<String> screen) {
  final lines = screen.map(clean).toList();
  final start = lines.lastIndexWhere((line) => line.trim() == 'Switch Model');
  if (start < 0) return null;
  final end = lines.indexWhere(
    (line) => line.contains('Keyboard:') && line.contains('Navigate') && line.contains('Select'),
    start + 1,
  );
  if (end < 0) return null;
  final body = lines.sublist(start + 1, end);
  final search = body.indexWhere((line) => line.trimLeft().startsWith('Search:'));
  final effort = body.indexWhere((line) => line.trimLeft().startsWith('Effort'));
  if (search < 0 || effort <= search) return null;
  final items = <MenuItem>[];
  for (final line in body.sublist(search + 1, effort)) {
    final text = line.trim();
    if (text.isEmpty || RegExp(r'^[─━\s]+$').hasMatch(text)) continue;
    final selected = text.startsWith('> ');
    final plain = selected ? text.substring(2).trim() : text;
    final currentSuffix = RegExp(r'\s*\(current(?:\s*·[^)]*)?\)$', caseSensitive: false);
    final current = currentSuffix.hasMatch(plain);
    final label = plain.replaceFirst(currentSuffix, '').trim();
    if (label.isEmpty || !RegExp(r'^[\w]').hasMatch(label)) continue;
    items.add(
      MenuItem(
        number: items.length + 1,
        label: label,
        description: '',
        selected: selected,
        current: current,
        isDefault: false,
      ),
    );
  }
  if (items.isEmpty || items.where((item) => item.selected).length != 1) return null;
  final query = body[search].trim().substring('Search:'.length).trim();
  return CliMenu(
    title: 'Switch Model',
    subtitle: query.isEmpty ? '' : '搜索：$query',
    items: items,
    notes: const [],
    hint: lines[end].trim(),
    sessionOnly: false,
  );
}

/// 解析 Antigravity `ask_question` 選擇 `Write-in...` 後進入的自由輸入畫面（`Your answer:` + `enter Submit · esc Back`）。
CliMenu? _writeInMenu(List<String> screen) {
  final lines = screen.map(clean).toList();
  var answerIndex = -1;
  for (var index = lines.length - 1; index >= 0 && index >= lines.length - 12; index--) {
    final trimmed = lines[index].trim();
    if (trimmed.startsWith('Your answer:')) {
      answerIndex = index;
      break;
    }
  }
  if (answerIndex < 0) return null;
  var hint = '';
  for (var index = answerIndex + 1; index < lines.length && index <= answerIndex + 5; index++) {
    final text = lines[index].trim();
    if (text.isEmpty || _rule.hasMatch(text)) continue;
    final lower = text.toLowerCase();
    if (lower.contains('enter') && (lower.contains('submit') || lower.contains('back'))) {
      hint = text;
      break;
    }
  }
  if (hint.isEmpty) return null;

  var title = '输入回答';
  var skippable = false;
  for (var index = answerIndex - 1; index >= 0 && index >= answerIndex - 12; index--) {
    final text = lines[index].trim();
    if (text.isEmpty || _rule.hasMatch(text)) continue;
    if (_skipHint.hasMatch(text)) skippable = true;
    if (_questionHeader.hasMatch(text)) {
      title = text;
      break;
    }
    if (text.startsWith('? ') && text.length > 2) {
      title = text.substring(2).trim();
      break;
    }
  }
  return CliMenu(
    title: title,
    subtitle: '输入自定义回答后发送',
    items: const [],
    notes: const [],
    hint: hint,
    sessionOnly: false,
    kind: MenuKind.question,
    skippable: skippable,
    textInput: true,
  );
}

bool _isFooterOnly(String text) =>
    _footerShortcuts.hasMatch(text) && !_navHint.hasMatch(text) && !text.toLowerCase().contains('esc to cancel');

/// 解析 Antigravity 的編號工具權限審批與提問面板（支援窄終端零縮排折行、多選 `[ ]`/`[x]`、Write-in 與長 diff）。
CliMenu? _promptMenu(List<String> screen) {
  final lines = screen.map(clean).toList();

  // 從畫面底部往上找明確的互動鍵盤提示列（略過純捷徑列 `? for shortcuts`）。
  var hintIndex = -1;
  var hint = '';
  for (var index = lines.length - 1, checked = 0; index >= 0 && checked < 8; index--) {
    final text = lines[index].trim();
    if (text.isEmpty || _rule.hasMatch(text)) continue;
    if (_isFooterOnly(text)) continue;
    checked++;
    if (_promptHint.hasMatch(text)) {
      // 若緊鄰上方還有更明確的 `↑/↓ Navigate` 提示列（下方是 `esc to cancel   Model · high` 狀態列），優先取上方。
      if (!_navHint.hasMatch(text)) {
        for (var above = index - 1; above >= 0 && above >= index - 3; above--) {
          final up = lines[above].trim();
          if (up.isEmpty || _rule.hasMatch(up)) continue;
          if (_navHint.hasMatch(up)) {
            hintIndex = above;
            hint = up;
            break;
          }
          break;
        }
      }
      if (hintIndex < 0) {
        hintIndex = index;
        hint = text;
      }
      break;
    }
  }
  if (hintIndex < 0) return null;
  // 排除斜杠命令補全提示（`tab Complete`）。
  if (hint.toLowerCase().contains('tab complete')) return null;

  // 在鍵盤提示上方找最後一個編號選項（允許最後一項在窄終端折行，最多跨 5 行）。
  var lastNumIndex = -1;
  for (var index = hintIndex - 1, gap = 0; index >= 0 && gap <= 6; index--) {
    final line = lines[index];
    final trimmed = line.trim();
    if (trimmed.isEmpty || _rule.hasMatch(trimmed)) {
      if (gap > 0) break;
      continue;
    }
    if (_numbered.hasMatch(line)) {
      lastNumIndex = index;
      break;
    }
    gap++;
  }
  if (lastNumIndex < 0) return null;

  // 往上收集嚴格遞減的連續編號（N, N-1, ..., 1），容許窄終端零縮排折行續行（兩項之間最多 5 行，不跨越分隔線）。
  final itemRows = <int>[lastNumIndex];
  var expected = int.parse(_numbered.firstMatch(lines[lastNumIndex])![2]!);
  var scan = lastNumIndex - 1;
  while (expected > 1 && scan >= 0) {
    var found = -1;
    for (var probe = scan, gap = 0; probe >= 0 && gap <= 5; probe--) {
      final line = lines[probe];
      final trimmed = line.trim();
      if (_rule.hasMatch(trimmed) || _transcriptMarker.hasMatch(line)) break;
      if (trimmed.isEmpty) {
        gap++;
        continue;
      }
      final match = _numbered.firstMatch(line);
      if (match != null) {
        final num = int.parse(match[2]!);
        if (num == expected - 1) found = probe;
        break;
      }
      // 問句或 Requesting permission 標題不可能屬於選項折行。
      if (trimmed.endsWith('?') || trimmed.toLowerCase().startsWith('requesting permission')) break;
      gap++;
    }
    if (found < 0) break;
    itemRows.insert(0, found);
    expected--;
    scan = found - 1;
  }
  if (expected != 1 || itemRows.length < 2) return null;

  final items = <MenuItem>[];
  for (var i = 0; i < itemRows.length; i++) {
    final row = itemRows[i];
    final nextBoundary = i + 1 < itemRows.length ? itemRows[i + 1] : hintIndex;
    final match = _numbered.firstMatch(lines[row])!;
    final parts = <String>[match[3]!.trim()];
    for (var cont = row + 1; cont < nextBoundary; cont++) {
      final trimmed = lines[cont].trim();
      if (trimmed.isEmpty || _rule.hasMatch(trimmed)) break;
      if (_navHint.hasMatch(trimmed) || trimmed.toLowerCase().startsWith('esc to cancel')) break;
      parts.add(trimmed);
    }
    var rawLabel = parts.join(' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    bool? checked;
    final box = _checkbox.firstMatch(rawLabel);
    if (box != null) {
      checked = box[1]!.toLowerCase() == 'x';
      rawLabel = box[2]!.trim();
    }
    final writeIn = _writeInLabel.hasMatch(rawLabel);
    items.add(
      MenuItem(
        number: int.parse(match[2]!),
        label: rawLabel,
        description: '',
        selected: match[1] != null,
        current: false,
        isDefault: false,
        checked: checked,
        writeIn: writeIn,
      ),
    );
  }

  if (items.length < 2 || items.where((item) => item.selected).length != 1) return null;

  // 往上讀取標題與請求內容：容許長 diff（最多 60 行）與無分隔線畫面（窄終端重畫時分隔線可能被略過或頂出）。
  final first = itemRows.first;
  final header = <String>[];
  var ruleIndex = -1;
  var category = '';
  for (var index = first - 1; index >= 0 && header.length < 60; index--) {
    final line = lines[index];
    final trimmed = line.trim();
    if (_rule.hasMatch(line)) {
      ruleIndex = index;
      break;
    }
    if (_transcriptMarker.hasMatch(line)) {
      break;
    }
    if (_knownCategories.contains(trimmed.toLowerCase())) {
      category = trimmed;
      break;
    }
    if (trimmed.startsWith('? ') && header.isNotEmpty) {
      break;
    }
    header.insert(0, line);
  }

  if (ruleIndex >= 0 && category.isEmpty) {
    for (var index = ruleIndex - 1; index >= 0 && index >= ruleIndex - 2; index--) {
      final text = lines[index].trim();
      if (text.isEmpty) continue;
      if (!_transcriptMarker.hasMatch(lines[index]) && !text.startsWith('? ')) {
        category = text;
      }
      break;
    }
  }

  final trimmedHeader = [
    for (final line in header)
      if (line.trim().isNotEmpty) line,
  ];
  final reqIndex = trimmedHeader.indexWhere(
    (line) => line.trimLeft().toLowerCase().startsWith('requesting permission for:'),
  );

  String title;
  var subtitle = '';
  String? detail;
  String? detailKind;
  var kind = MenuKind.menu;
  final lowerCat = category.toLowerCase();
  final multiSelect = items.any((item) => item.checked != null) || _multiHint.hasMatch(hint);
  final skippable = _skipHint.hasMatch(hint);

  if (reqIndex >= 0) {
    kind = MenuKind.approval;
    final detailLines = <String>[];
    final after = <String>[];
    var inDetail = true;
    for (var i = reqIndex + 1; i < trimmedHeader.length; i++) {
      final line = trimmedHeader[i];
      final indented = line.startsWith('  ') || line.startsWith('\t');
      if (inDetail && indented) {
        detailLines.add(line.trim());
      } else {
        inDetail = false;
        after.add(line.trim());
      }
    }
    if (detailLines.isNotEmpty) {
      detail = detailLines.join('\n');
      detailKind = lowerCat == 'command' ? 'command' : 'text';
    }
    title = after.isNotEmpty ? after.first : (category.isNotEmpty ? category : '需要权限确认');
    if (after.length > 1) subtitle = after.skip(1).join(' ');
  } else if (lowerCat == 'pending edit' ||
      lowerCat == 'create file' ||
      trimmedHeader.any((line) {
        final t = line.trim().toLowerCase();
        return t == 'accept this file edit?' || t == 'allow creation of this file?';
      })) {
    kind = MenuKind.approval;
    final plain = [for (final line in trimmedHeader) line.trim()];
    final questionIdx = plain.lastIndexWhere((line) => line.endsWith('?'));
    title = questionIdx >= 0 ? plain[questionIdx] : (category.isNotEmpty ? category : '确认文件更改？');
    final above = questionIdx >= 0 ? plain.sublist(0, questionIdx) : plain;
    final diffLines = <String>[];
    final metaLines = <String>[];
    for (final line in above) {
      if (_autoApproveTip.hasMatch(line)) continue;
      if (_diffLine.hasMatch(line)) {
        diffLines.add(line);
      } else if (metaLines.isEmpty && (_fileHeader.hasMatch(line) || line.contains('/'))) {
        metaLines.add(line);
      } else {
        diffLines.add(line);
      }
    }
    if (metaLines.isNotEmpty) subtitle = metaLines.join(' ');
    if (diffLines.isNotEmpty) {
      detail = diffLines.join('\n');
      detailKind = 'diff';
    }
  } else if (lowerCat == 'file access' ||
      trimmedHeader.any((line) => line.trim().toLowerCase() == 'allow access to this file?')) {
    kind = MenuKind.approval;
    final plain = [for (final line in trimmedHeader) line.trim()];
    final questionIdx = plain.lastIndexWhere((line) => line.endsWith('?'));
    title = questionIdx >= 0 ? plain[questionIdx] : '允许访问这个文件？';
    final info = questionIdx >= 0 ? plain.sublist(0, questionIdx) : plain;
    if (info.isNotEmpty) {
      detail = info.join('\n');
      detailKind = 'text';
    }
  } else {
    final plainHeader = [for (final line in trimmedHeader) line.trim()];
    final isQuestion =
        lowerCat == 'question' || multiSelect || plainHeader.any((line) => _questionHeader.hasMatch(line));
    final looksApproval =
        _approvalCategories.contains(lowerCat) ||
        (plainHeader.isNotEmpty &&
            plainHeader.last.endsWith('?') &&
            items.any((item) => RegExp(r'^(?:yes|no),\s', caseSensitive: false).hasMatch(item.label)));
    if (isQuestion) {
      kind = MenuKind.question;
      final qIdx = plainHeader.indexWhere((line) => _questionHeader.hasMatch(line));
      if (qIdx >= 0) {
        title = plainHeader[qIdx];
        final rest = [...plainHeader.sublist(0, qIdx), ...plainHeader.sublist(qIdx + 1)];
        if (rest.isNotEmpty) subtitle = rest.join('\n');
      } else {
        title = plainHeader.isNotEmpty ? plainHeader.first : category;
        if (plainHeader.length > 1) subtitle = plainHeader.skip(1).join('\n');
      }
    } else if (looksApproval) {
      kind = MenuKind.approval;
      final qIdx = plainHeader.lastIndexWhere((line) => line.endsWith('?'));
      if (qIdx >= 0) {
        title = plainHeader[qIdx];
        final info = plainHeader.sublist(0, qIdx).where((line) => !_autoApproveTip.hasMatch(line)).toList();
        if (info.isNotEmpty) {
          detail = info.join('\n');
          detailKind = lowerCat == 'command' ? 'command' : 'text';
        }
      } else {
        title = plainHeader.isNotEmpty ? plainHeader.first : category;
        if (plainHeader.length > 1) subtitle = plainHeader.skip(1).join('\n');
      }
    } else {
      // 既無分隔線也無已知類別與問句時，為避免誤認回覆中的普通編號清單，要求必須有分隔線。
      if (ruleIndex < 0 && category.isEmpty) return null;
      title = plainHeader.isNotEmpty ? plainHeader.first : category;
      if (plainHeader.length > 1) subtitle = plainHeader.skip(1).join('\n');
    }
  }

  if (title.isEmpty) return null;
  return CliMenu(
    title: title,
    subtitle: subtitle,
    items: items,
    notes: const [],
    hint: hint,
    sessionOnly: false,
    detail: detail,
    detailKind: detailKind,
    kind: kind,
    multiSelect: multiSelect,
    skippable: skippable,
  );
}

/// 解析無編號選擇面板（例如資料夾信任、`Permission Config Editor` 等明確具備 `↑/↓ Navigate` 與 `enter` 的清單）。
/// 嚴格排除斜杠命令補全（`tab Complete`、`> /cmd`）、主輸入框（`> `）與首次引導（`[Next]`/`[Done]`）。
CliMenu? _unnumberedMenu(List<String> screen) {
  final lines = screen.map(clean).toList();
  var hintIndex = -1;
  var hint = '';
  for (var index = lines.length - 1, checked = 0; index >= 0 && checked < 6; index--) {
    final text = lines[index].trim();
    if (text.isEmpty || _rule.hasMatch(text)) continue;
    checked++;
    final lower = text.toLowerCase();
    if (_navHint.hasMatch(text) && lower.contains('enter')) {
      if (lower.contains('tab complete')) return null;
      hintIndex = index;
      hint = text;
      break;
    }
  }
  if (hintIndex < 0) return null;
  // 首次引導配色／條款頁留給使用者閱讀與操作，不強行拆成按鈕。
  for (var index = hintIndex - 1; index >= 0 && index >= hintIndex - 12; index--) {
    final trimmed = lines[index].trim();
    if (trimmed.contains('[Next]') || trimmed.contains('[Done]')) return null;
  }

  // 在鍵盤提示上方找 `> <選項>` 游標列。
  var cursorRow = -1;
  for (var index = hintIndex - 1; index >= 0 && index >= hintIndex - 12; index--) {
    final trimmed = lines[index].trimLeft();
    if (trimmed.startsWith('> ')) {
      final label = trimmed.substring(2).trim();
      if (label.isEmpty || label.startsWith('/')) return null;
      if (_numbered.hasMatch(lines[index])) return null;
      cursorRow = index;
      break;
    }
  }
  if (cursorRow < 0) return null;

  final cursorLine = lines[cursorRow];
  final labelIndent = cursorLine.indexOf('>') + 2;

  bool isSibling(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || _rule.hasMatch(trimmed)) return false;
    if (trimmed.startsWith('>') || trimmed.startsWith('/')) return false;
    final indent = line.length - line.trimLeft().length;
    if ((indent - labelIndent).abs() > 1) return false;
    // 排除下方描述行（通常比選項更長且含說明句，或為問句）。
    if (trimmed.endsWith('?') || trimmed.endsWith(':')) return false;
    return trimmed.length <= 64;
  }

  var top = cursorRow;
  while (top > 0 && isSibling(lines[top - 1])) {
    top--;
  }
  var bottom = cursorRow;
  while (bottom + 1 < hintIndex && isSibling(lines[bottom + 1])) {
    bottom++;
  }

  final items = <MenuItem>[];
  for (var index = top; index <= bottom; index++) {
    final isCur = index == cursorRow;
    final label = isCur ? lines[index].trimLeft().substring(2).trim() : lines[index].trim();
    if (label.isEmpty) continue;
    items.add(
      MenuItem(
        number: items.length + 1,
        label: label,
        description: '',
        selected: isCur,
        current: false,
        isDefault: false,
      ),
    );
  }
  if (items.length < 2) return null;

  final header = <String>[];
  for (var index = top - 1; index >= 0 && header.length < 8; index--) {
    final trimmed = lines[index].trim();
    if (_rule.hasMatch(trimmed) || _transcriptMarker.hasMatch(lines[index])) break;
    if (trimmed.isEmpty) {
      if (header.isNotEmpty) break;
      continue;
    }
    header.insert(0, trimmed);
  }
  if (header.isEmpty) return null;
  final isTrust = header.any((line) => line.contains('Do you trust the contents of this project?'));
  return CliMenu(
    title: header.first,
    subtitle: header.skip(1).join('\n'),
    items: items,
    notes: const [],
    hint: hint,
    sessionOnly: false,
    kind: isTrust ? MenuKind.approval : MenuKind.menu,
  );
}

/// 從 Antigravity 底部提示列讀出目前的執行模式（manual / accept-edits / auto / plan）；
/// 正開著互動選單或權限確認框、或讀不到提示列時傳回 null，避免誤送 Shift+Tab。
String? agyFooterMode(List<String> screen) {
  if (agyMenu(screen) != null) return null;
  var checked = 0;
  var sawShortcuts = false;
  String? banner;
  for (var index = screen.length - 1; index >= 0 && checked < 10; index--) {
    final line = clean(screen[index]);
    if (blank(line)) continue;
    checked++;
    if (line.contains('esc to cancel') || line.contains('↑/↓ Navigate')) return null;
    if (_footerShortcuts.hasMatch(line)) {
      sawShortcuts = true;
      final match = _modePrefix.firstMatch(line);
      if (match != null) return match[1]!.toLowerCase();
    }
    final modeMatch = _modeBanner.firstMatch(line);
    if (modeMatch != null) {
      banner = modeMatch[1]!.toLowerCase();
    }
  }
  if (banner != null) return banner;
  return sawShortcuts ? 'manual' : null;
}

final agyMenuText = MenuText(
  titles: [
    (RegExp(r'^Switch Model$'), '选择模型'),
    (RegExp(r'^Run this command\?$', caseSensitive: false), '允许运行这条命令？'),
    (RegExp(r'^Accept this file edit\?$', caseSensitive: false), '允许修改这个文件？'),
    (RegExp(r'^Allow creation of this file\?$', caseSensitive: false), '允许创建这个文件？'),
    (RegExp(r'^Allow access to this file\?$', caseSensitive: false), '允许访问这个文件？'),
    (RegExp(r'^Allow access to this URL\?$', caseSensitive: false), '允许访问这个链接？'),
    (RegExp(r'^Allow calling this tool\?$', caseSensitive: false), '允许调用这个工具？'),
    (RegExp(r'^Do you trust the contents of this project\?$', caseSensitive: false), '是否信任此项目目录？'),
    (RegExp(r'^Permission Config Editor$', caseSensitive: false), '权限配置'),
    (RegExp(r'^Question\s+(\d+/\d+)\s*:\s*(.+)$', caseSensitive: false), r'问题 $1：$2'),
  ],
  patterns: [
    (RegExp(r'^Yes, and always allow in this conversation for (.+)$', caseSensitive: false), r'本会话始终允许（$1）'),
    (RegExp(r'^Yes, and always allow for (.+?)\s*\(Persist to [^)]+\)$', caseSensitive: false), r'永久允许（$1）'),
    (RegExp(r'^Yes, and always allow for (.+)$', caseSensitive: false), r'始终允许（$1）'),
    (RegExp(r'^Yes, and always allow access to (.+?)\s+in this conversation$', caseSensitive: false), r'本会话始终允许访问（$1）'),
    (RegExp(r'^Yes, and always allow access to (.+?)\s*\(Persist to [^)]+\)$', caseSensitive: false), r'永久允许访问（$1）'),
    (RegExp(r'^Yes, and always allow tool (.+?)\s+in this conversation$', caseSensitive: false), r'本会话始终允许工具（$1）'),
    (RegExp(r'^Yes, and always allow tool (.+?)\s*\(Persist to [^)]+\)$', caseSensitive: false), r'永久允许工具（$1）'),
    (
      RegExp(r'^Yes, and always grant permission for (.+?)\s+in this conversation$', caseSensitive: false),
      r'本会话始终授权（$1）',
    ),
    (RegExp(r'^Yes, and always grant permission for (.+?)\s*\(Persist to [^)]+\)$', caseSensitive: false), r'永久授权（$1）'),
    (RegExp(r'^Yes, and always allow (.+?)\s+in this conversation$', caseSensitive: false), r'本会话始终允许（$1）'),
    (RegExp(r'^Yes, and always allow (.+?)\s*\(Persist to [^)]+\)$', caseSensitive: false), r'永久允许（$1）'),
    (RegExp(r'^No, and always deny (.+?)\s+in this conversation$', caseSensitive: false), r'本会话始终拒绝（$1）'),
    (RegExp(r'^No, and always deny (.+?)\s*\(Persist to [^)]+\)$', caseSensitive: false), r'永久拒绝（$1）'),
  ],
  labels: const {
    'yes, run command': '允许运行',
    'yes, accept this change': '允许修改',
    'no, reject this change': '拒绝修改',
    'yes, allow creation': '允许创建',
    'no, deny creation': '拒绝创建',
    'yes, allow access': '允许访问',
    'no, deny access': '拒绝访问',
    'yes, allow tool call': '允许调用',
    'no, deny tool call': '拒绝调用',
    'yes, grant permission': '允许授权',
    'no, deny permission': '拒绝授权',
    'yes, allow': '允许',
    'yes, approve': '批准',
    'yes, proceed': '继续执行',
    'yes, elevate': '允许提权',
    'yes': '允许',
    'yes, i trust this folder': '信任此文件夹',
    'no, cancel': '拒绝',
    'no, deny': '拒绝',
    'no, exit': '拒绝并退出',
    'write-in...': '输入其他回答…',
    'write-in…': '输入其他回答…',
  },
);

final _agyModelWarning = RegExp(
  r'(?:is\s+not\s+recognized\s+as\s+a\s+known\s+model|--effort\s+is\s+not\s+supported\s+for\s+model)',
  caseSensitive: false,
);

/// 1.5.17+ 的認證失敗與模型參數警告只寫入原生終端，transcript 沒有對應的 ERROR_MESSAGE。
String? agyTerminalNotice(List<String> lines) {
  final cleaned = [for (final line in lines) clean(line)];
  final execStart = cleaned.lastIndexWhere((line) => line.trimLeft().startsWith('⚠ agent executor error:'));
  var warnRow = -1;
  for (var i = cleaned.length - 1; i >= 0; i--) {
    final row = cleaned[i].trim();
    if (row.isEmpty) continue;
    final joined = i + 1 < cleaned.length && cleaned[i + 1].trim().isNotEmpty ? '$row ${cleaned[i + 1].trim()}' : row;
    if (_agyModelWarning.hasMatch(row) || _agyModelWarning.hasMatch(joined)) {
      warnRow = i;
      break;
    }
  }
  if (warnRow >= 0 && warnRow >= execStart) {
    return 'Antigravity 未识别所选模型，已回退至默认模型';
  }
  if (execStart < 0) return null;
  final parts = <String>[];
  for (final line in cleaned.skip(execStart).take(12)) {
    if (line.trim().isEmpty) break;
    parts.add(line.trim());
    if (line.trimLeft().startsWith('Error ID:')) break;
  }
  final text = parts.join('\n');
  return text.length > 2000 ? text.substring(0, 2000) : text;
}
