// Antigravity CLI 的細粒度權限規則（~/.gemini/antigravity-cli/settings.json 的 `permissions`）：
// - 允許（allow）、詢問（ask）、拒絕（deny）三份清單，優先順序嚴格為 Deny > Ask > Allow。
// - 每條規則為 `action(target)` 格式，例如 `command(git)`、`command(cargo test)`、`command(regex:...)`、
//   `read_file(/path)`、`write_file(src/)`、`read_url(github.com)`、`mcp(server/*)`。
// - 提供審批卡片用的智慧命令前綴提取，將完整長命令收斂為可重複使用的前綴規則候選，避免每次微調參數都要重新批准。
import '../logic/agent_native.dart';
import 'claude_permissions.dart' show RuleKind, ruleKinds;

export 'claude_permissions.dart' show RuleKind, ruleKinds;

/// 官方支援的權限動作前綴。
const agyPermissionActions = [
  'command',
  'read_file',
  'write_file',
  'read_url',
  'execute_url',
  'download_url',
  'mcp',
  'unsandboxed',
];

final _actionRulePattern = RegExp(r'^([a-z_]+)\((.+)\)$');

List<String> _listAt(JsonObject settings, List<String> path) {
  final value = getPath(settings, path);
  return value is List
      ? [
          for (final item in value)
            if (item is String && item.trim().isNotEmpty) item.trim(),
        ]
      : [];
}

JsonObject _withList(JsonObject settings, List<String> path, List<String> list) =>
    setPath(settings, path, list.isEmpty ? null : list);

/// settings.json 裡某一種權限規則（`permissions.allow` / `ask` / `deny`）。
List<String> agyRulesOf(JsonObject settings, RuleKind kind) => _listAt(settings, ['permissions', kind.name]);

/// 將使用者輸入的規則文字正規化；若 [asCommandIfBare] 為真且未帶 `action(...)`，自動補上 `command(...)`。
String normalizeAgyRule(String raw, {bool asCommandIfBare = false}) {
  final text = raw.trim();
  if (text.isEmpty) return '';
  final match = _actionRulePattern.firstMatch(text);
  if (match != null && agyPermissionActions.contains(match[1])) {
    return '${match[1]}(${match[2]!.trim()})';
  }
  if (asCommandIfBare && !text.contains('(') && !text.contains(')')) {
    return 'command($text)';
  }
  return text;
}

/// 檢查規則是否為合法的 Antigravity `action(target)` 格式。
bool isValidAgyRule(String raw) {
  final text = raw.trim();
  final match = _actionRulePattern.firstMatch(text);
  return match != null && agyPermissionActions.contains(match[1]) && match[2]!.trim().isNotEmpty;
}

/// 檢查某條規則是否已存在於拒絕清單（Deny 優先於 Allow，不可靜默覆蓋）。
bool agyHasDenyRule(JsonObject settings, String rule) {
  final normalized = normalizeAgyRule(rule, asCommandIfBare: true);
  if (normalized.isEmpty) return false;
  return agyRulesOf(settings, RuleKind.deny).contains(normalized);
}

/// 加入單條規則：若同一條存在於其他清單則一併移至目標清單（保留原檔其他設定）。
JsonObject agyWithRule(JsonObject settings, RuleKind kind, String rule, {bool asCommandIfBare = false}) {
  final text = normalizeAgyRule(rule, asCommandIfBare: asCommandIfBare);
  if (text.isEmpty) return settings;
  var next = settings;
  for (final other in ruleKinds) {
    if (other.id == kind) continue;
    final filtered = [
      for (final item in agyRulesOf(next, other.id))
        if (item != text) item,
    ];
    if (filtered.length != agyRulesOf(next, other.id).length) {
      next = _withList(next, ['permissions', other.id.name], filtered);
    }
  }
  final list = agyRulesOf(next, kind);
  return list.contains(text) ? next : _withList(next, ['permissions', kind.name], [...list, text]);
}

/// 批次加入多條規則（用於複合命令一次加入多條前綴）。
JsonObject agyWithRules(JsonObject settings, RuleKind kind, Iterable<String> rules, {bool asCommandIfBare = false}) {
  var next = settings;
  for (final rule in rules) {
    next = agyWithRule(next, kind, rule, asCommandIfBare: asCommandIfBare);
  }
  return next;
}

/// 移除單條規則（清單空了就清理對應鍵）。
JsonObject agyWithoutRule(JsonObject settings, RuleKind kind, String rule) => _withList(
  settings,
  ['permissions', kind.name],
  [
    for (final item in agyRulesOf(settings, kind))
      if (item != rule) item,
  ],
);

/// 三種權限規則各有幾條（沒有的不列）。
String agyRuleCounts(JsonObject settings) => [
  for (final kind in ruleKinds)
    if (agyRulesOf(settings, kind.id).isNotEmpty) '${kind.label} ${agyRulesOf(settings, kind.id).length}',
].join(' · ');

/// 全部權限規則總數。
int agyRuleTotal(JsonObject? settings) {
  if (settings == null) return 0;
  return ruleKinds.fold(0, (sum, kind) => sum + agyRulesOf(settings, kind.id).length);
}

// ── 審批卡片用的智慧命令前綴提取 ─────────────────────────────────────────────

/// 一組可點選的允許前綴規則候選。
class AgyRuleSuggestion {
  const AgyRuleSuggestion({required this.label, required this.rules, required this.hint, this.risky = false});

  /// 膠囊上顯示的簡短標籤。
  final String label;

  /// 要寫入 `permissions.allow` 的一條或多條規則。
  final List<String> rules;

  /// 適用範圍說明。
  final String hint;

  /// 是否屬於高風險命令前綴（不作預設首選）。
  final bool risky;
}

/// 審批命令的前綴分析結果。
class AgyCommandAnalysis {
  const AgyCommandAnalysis({required this.suggestions, required this.needsExactOrRegex, required this.risky});

  final List<AgyRuleSuggestion> suggestions;

  /// 命令含指令替換、反引號、大括號展開等語法時，Antigravity 會關閉前綴比對，改要求整行精準比對或 `regex:`。
  final bool needsExactOrRegex;

  /// 命令是否含高風險動作。
  final bool risky;
}

const _subcommandTools = {
  'git',
  'cargo',
  'npm',
  'npx',
  'pnpm',
  'yarn',
  'flutter',
  'dart',
  'docker',
  'docker-compose',
  'kubectl',
  'helm',
  'gh',
  'brew',
  'apt',
  'apt-get',
  'pip',
  'pip3',
  'uv',
  'poetry',
  'go',
  'rustup',
  'systemctl',
  'journalctl',
  'xcrun',
  'agy',
  'claude',
  'codex',
  'tap-code',
};

const _threeTokenHeads = {'npm', 'pnpm', 'yarn'};
const _threeTokenSub = {'run', 'exec', 'dlx'};

const _hostTools = {'ssh', 'scp'};

const _transparentWrappers = {'env', 'nohup', 'nice', 'command'};

const _riskyCommands = {
  'rm',
  'sudo',
  'su',
  'dd',
  'mkfs',
  'fdisk',
  'chmod',
  'chown',
  'kill',
  'pkill',
  'killall',
  'shutdown',
  'reboot',
  'poweroff',
  'mv',
};

final _envAssign = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*=');
final _subcmdToken = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:@-]*$');
final _braceExpand = RegExp(r'\{[^}\s]+,[^}\s]+\}');

/// 偵測是否含 Antigravity 官方禁用前綴比對的 shell 語法（`$(...)`、反引號、`<(`、`$((`、引號外 `{a,b}`）。
bool _hasNonPrefixShellConstruct(String command) {
  var inSingle = false;
  var inDouble = false;
  for (var i = 0; i < command.length; i++) {
    final ch = command[i];
    if (ch == r'\' && !inSingle && i + 1 < command.length) {
      i++;
      continue;
    }
    if (ch == "'" && !inDouble) {
      inSingle = !inSingle;
      continue;
    }
    if (ch == '"' && !inSingle) {
      inDouble = !inDouble;
      continue;
    }
    if (inSingle) continue;
    if (ch == '`') return true;
    if (ch == r'$' && i + 1 < command.length && command[i + 1] == '(') return true;
    if (!inDouble && (ch == '<' || ch == '>') && i + 1 < command.length && command[i + 1] == '(') {
      return true;
    }
  }
  // 引號外的大括號展開（粗檢，避開單引號內字面量）。
  final unquoted = command.replaceAll(RegExp(r"'[^']*'"), '').replaceAll(RegExp(r'"[^"]*"'), '');
  return _braceExpand.hasMatch(unquoted);
}

/// 依引號外的 `&&`、`||`、`;`、`|`、換行拆成各個簡單命令段。
List<String> _splitCommandSegments(String raw) {
  final segments = <String>[];
  final buf = StringBuffer();
  var inSingle = false;
  var inDouble = false;

  void flush() {
    final seg = buf.toString().trim();
    if (seg.isNotEmpty) segments.add(seg);
    buf.clear();
  }

  for (var i = 0; i < raw.length; i++) {
    final ch = raw[i];
    if (ch == r'\' && !inSingle && i + 1 < raw.length) {
      if (raw[i + 1] == '\n') {
        i++;
        buf.write(' ');
        continue;
      }
      buf.write(ch);
      buf.write(raw[++i]);
      continue;
    }
    if (ch == "'" && !inDouble) {
      inSingle = !inSingle;
      buf.write(ch);
      continue;
    }
    if (ch == '"' && !inSingle) {
      inDouble = !inDouble;
      buf.write(ch);
      continue;
    }
    if (!inSingle && !inDouble) {
      if (ch == ';' || ch == '\n') {
        flush();
        continue;
      }
      if ((ch == '&' || ch == '|') && i + 1 < raw.length && raw[i + 1] == ch) {
        flush();
        i++;
        continue;
      }
      if (ch == '|') {
        flush();
        continue;
      }
    }
    buf.write(ch);
  }
  flush();
  return segments;
}

/// 將單個命令段切為詞元（保留引號內完整詞元並去掉外層引號）。
List<String> _tokenize(String segment) {
  final tokens = <String>[];
  final buf = StringBuffer();
  var inSingle = false;
  var inDouble = false;
  var hasToken = false;

  void push() {
    if (!hasToken) return;
    tokens.add(buf.toString());
    buf.clear();
    hasToken = false;
  }

  for (var i = 0; i < segment.length; i++) {
    final ch = segment[i];
    if (ch == r'\' && !inSingle && i + 1 < segment.length) {
      hasToken = true;
      buf.write(segment[++i]);
      continue;
    }
    if (ch == "'" && !inDouble) {
      inSingle = !inSingle;
      hasToken = true;
      continue;
    }
    if (ch == '"' && !inSingle) {
      inDouble = !inDouble;
      hasToken = true;
      continue;
    }
    if (!inSingle && !inDouble && (ch == ' ' || ch == '\t' || ch == '\r')) {
      push();
      continue;
    }
    hasToken = true;
    buf.write(ch);
  }
  push();
  return tokens;
}

/// 剝除前導環境變數賦值與透明包裝器（`env`、`nohup`、`nice`、`timeout <值>`）。
List<String> _stripWrappers(List<String> tokens) {
  var i = 0;
  while (i < tokens.length) {
    final tok = tokens[i];
    if (_envAssign.hasMatch(tok)) {
      i++;
      continue;
    }
    if (tok == 'timeout') {
      i++;
      while (i < tokens.length && tokens[i].startsWith('-')) {
        i++;
      }
      if (i < tokens.length) i++; // 略過逾時秒數
      continue;
    }
    if (_transparentWrappers.contains(tok)) {
      i++;
      while (i < tokens.length && (tokens[i].startsWith('-') || _envAssign.hasMatch(tokens[i]))) {
        i++;
      }
      continue;
    }
    break;
  }
  return tokens.sublist(i);
}

String _baseName(String cmd) {
  final slash = cmd.lastIndexOf('/');
  return slash >= 0 ? cmd.substring(slash + 1) : cmd;
}

({String narrow, String broad, bool risky})? _prefixesForSegment(String segment) {
  final tokens = _stripWrappers(_tokenize(segment));
  if (tokens.isEmpty) return null;
  final head = tokens.first;
  if (head.isEmpty || head.startsWith('#') || head == 'cd' || head == 'export' || head == 'true' || head == 'false') {
    return null;
  }
  final base = _baseName(head);
  final risky = _riskyCommands.contains(base);

  if (tokens.length >= 3 &&
      _threeTokenHeads.contains(base) &&
      _threeTokenSub.contains(tokens[1]) &&
      !tokens[2].startsWith('-') &&
      _subcmdToken.hasMatch(tokens[2])) {
    return (narrow: '$head ${tokens[1]} ${tokens[2]}', broad: '$head ${tokens[1]}', risky: risky);
  }

  if (tokens.length >= 2 && _hostTools.contains(base) && !tokens[1].startsWith('-') && !tokens[1].contains('/')) {
    return (narrow: '$head ${tokens[1]}', broad: head, risky: risky);
  }

  if (tokens.length >= 2 && _subcommandTools.contains(base)) {
    final second = tokens[1];
    if (!second.startsWith('-') && !second.contains('/') && _subcmdToken.hasMatch(second)) {
      return (narrow: '$head $second', broad: head, risky: risky);
    }
    // 支援 `git -C <dir> <subcmd>` 這類常見帶目錄旗標的精準前綴。
    if (base == 'git' &&
        tokens.length >= 4 &&
        second == '-C' &&
        !tokens[3].startsWith('-') &&
        _subcmdToken.hasMatch(tokens[3])) {
      final exactWithDir = '$head -C ${tokens[2]} ${tokens[3]}';
      if (exactWithDir.length <= 72) {
        return (narrow: exactWithDir, broad: head, risky: risky);
      }
    }
  }

  if (risky && tokens.length >= 2 && !tokens[1].startsWith('/')) {
    return (narrow: '$head ${tokens[1]}', broad: head, risky: true);
  }

  return (narrow: head, broad: head, risky: risky);
}

/// 針對審批卡片上的終端命令，產出符合 Antigravity 官方 `command(...)` 前綴語義的建議清單。
AgyCommandAnalysis agyCommandRuleSuggestions(String rawCommand) {
  final trimmed = rawCommand.trim();
  if (trimmed.isEmpty) {
    return const AgyCommandAnalysis(suggestions: [], needsExactOrRegex: false, risky: false);
  }
  final needsExactOrRegex = _hasNonPrefixShellConstruct(trimmed);
  final segments = _splitCommandSegments(trimmed);
  final extracted = <({String narrow, String broad, bool risky})>[];
  for (final seg in segments) {
    final info = _prefixesForSegment(seg);
    if (info != null) extracted.add(info);
  }
  if (extracted.isEmpty) {
    return AgyCommandAnalysis(suggestions: const [], needsExactOrRegex: needsExactOrRegex, risky: false);
  }

  final anyRisky = extracted.any((e) => e.risky);
  final suggestions = <AgyRuleSuggestion>[];
  final seen = <String>{};

  void addSuggestion(String label, List<String> rules, String hint, {bool risky = false}) {
    final cleanRules = [
      for (final r in rules)
        if (r.trim().isNotEmpty) r.trim(),
    ];
    if (cleanRules.isEmpty) return;
    final key = cleanRules.join('\n');
    if (seen.add(key)) {
      suggestions.add(AgyRuleSuggestion(label: label, rules: cleanRules, hint: hint, risky: risky));
    }
  }

  final narrowRules = <String>[];
  final broadRules = <String>[];
  for (final item in extracted) {
    final nr = 'command(${item.narrow})';
    if (!narrowRules.contains(nr)) narrowRules.add(nr);
    final br = 'command(${item.broad})';
    if (!broadRules.contains(br)) broadRules.add(br);
  }

  if (extracted.length == 1) {
    final only = extracted.first;
    addSuggestion(
      'command(${only.narrow})',
      ['command(${only.narrow})'],
      only.narrow == only.broad ? '允许以此命令开头的所有调用' : '仅允许此类子命令，不放开整个工具',
      risky: only.risky,
    );
    if (only.broad != only.narrow && !only.risky) {
      addSuggestion('command(${only.broad})', ['command(${only.broad})'], '允许此工具的全部子命令');
    }
  } else {
    // 複合命令（&& / | / ;）：提供一次允許本條涉及的全部精準前綴，以及（若安全）共用主命令前綴。
    addSuggestion(
      narrowRules.length == 1 ? narrowRules.first : '全部 ${narrowRules.length} 条前缀',
      narrowRules,
      narrowRules.length == 1 ? '本条复合命令均匹配此前缀' : '一次写入本条命令涉及的全部子命令前缀',
      risky: anyRisky,
    );
    if (!anyRisky && broadRules.join('\n') != narrowRules.join('\n')) {
      addSuggestion(
        broadRules.length == 1 ? broadRules.first : '合并 ${broadRules.length} 个主命令',
        broadRules,
        broadRules.length == 1 ? '统一允许此工具的全部子命令' : '按主命令放行本条涉及的各工具',
      );
    }
  }

  // 若含 $(...) 等禁止前綴比對的語法，額外提供一條基於首詞的 regex 參考規則。
  if (needsExactOrRegex && !anyRisky) {
    final firstBroad = extracted.first.broad;
    final escaped = RegExp.escape(firstBroad);
    addSuggestion('command(regex:$escaped .*)', ['command(regex:$escaped .*)'], '正则规则可跨过指令替换限制（请确认范围安全）', risky: true);
  }

  return AgyCommandAnalysis(suggestions: suggestions, needsExactOrRegex: needsExactOrRegex, risky: anyRisky);
}
