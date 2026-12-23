// Codex 批准過的命令（$CODEX_HOME/rules/default.rules）：在它的終端選「Yes, and don't ask again for commands that start with
// …」時，Codex 在這個檔最後加一行 `prefix_rule(pattern=["git", "status"], decision="allow")`（0.166 實際寫的樣子：一個 token
// 一個 JSON 字串，沒有檔頭與註解）。執行中的 Codex 只在開始時讀一次。對應 web/src/cli/codex/permissions.ts；測試在
// test/logic/codex_permissions_test.dart（搬自 web/src/cli/codex/permissions.test.ts）。
import 'dart:convert';

/// 一條 prefix_rule：[raw] 是檔案裡的那一行（拿掉時照它找，不照位置）；[prefix] 是命令的開頭（一個 token 一段，可以互換
/// 的幾個寫成「a | b」）；[decision] 是 allow、prompt、forbidden（沒寫是 allow）。
typedef PrefixRule = ({String raw, String prefix, String decision});

/// 一層 pattern（`[...]`）：從 `[` 開始照括號配對，傳回裡面的文字；配不起來是 null。
String? _bracketed(String text, int start) {
  var depth = 0;
  var quoted = false;
  for (var index = start; index < text.length; index++) {
    final char = text[index];
    if (quoted) {
      if (char == r'\') {
        index++;
      } else if (char == '"') {
        quoted = false;
      }
      continue;
    }
    if (char == '"') {
      quoted = true;
    } else if (char == '[') {
      depth++;
    } else if (char == ']' && --depth == 0) {
      return text.substring(start, index + 1);
    }
  }
  return null;
}

/// 一個 token：字串照樣，可以互換的（list）寫成「a | b」。
String _token(Object? value) => value is List ? value.map(_token).join(' | ') : '$value';

final _rule = RegExp(r'^prefix_rule\s*\(.*\)$', dotAll: false);
final _decision = RegExp(r'decision\s*=\s*"([^"]*)"');
final _call = RegExp(r'^[A-Za-z_]\w*\s*\(');

/// 一行是不是一條讀得懂的 prefix_rule；不是傳回 null。
PrefixRule? prefixRule(String line) {
  final raw = line.trim();
  if (!_rule.hasMatch(raw)) return null;
  final at = raw.indexOf('pattern');
  final open = at < 0 ? -1 : raw.indexOf('[', at);
  final list = open < 0 ? null : _bracketed(raw, open);
  if (list == null) return null;
  Object? pattern;
  try {
    pattern = jsonDecode(list);
  } on FormatException {
    return null;
  }
  if (pattern is! List || pattern.isEmpty) return null;
  final decision = _decision.firstMatch(raw)?.group(1) ?? 'allow';
  return (raw: raw, prefix: pattern.map(_token).join(' '), decision: decision);
}

/// 檔案裡讀得懂的 prefix_rule（Codex 自己寫的都是一行一條）；其他的敘述（network_rule、跨行或手寫的）算在 `others`，到
/// 原文裡看。
({List<PrefixRule> rules, int others}) prefixRules(String text) {
  final rules = <PrefixRule>[];
  var others = 0;
  for (final line in text.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
    final rule = prefixRule(trimmed);
    if (rule != null) {
      rules.add(rule);
    } else if (_call.hasMatch(trimmed)) {
      others++;
    }
  }
  return (rules: rules, others: others);
}

/// 拿掉一條（照那一行的文字找第一個，其他行原樣）。
String withoutPrefixRule(String text, String raw) {
  final lines = text.split('\n');
  final at = lines.indexWhere((line) => line.trim() == raw);
  if (at < 0) return text;
  lines.removeAt(at);
  return lines.join('\n');
}

/// 允許、詢問、禁止。
const decisions = {'allow': '允许', 'prompt': '询问', 'forbidden': '禁止'};
