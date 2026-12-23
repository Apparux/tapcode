// CLI 自己的設定檔（settings.json 這類 JSON）每一項怎麼讀、怎麼寫回去：其他的鍵照原樣、順序不變。對應
// web/src/agentNative.ts 的 parseSettings、getPath、getText、setPath、settingsText（config.toml 的 tomlTop、withTomlTop
// 做設定 → Agent 時再搬）。測試在 test/logic/agent_native_test.dart（搬自 web/src/agentNative.test.ts）。
import 'dart:convert';

typedef JsonObject = Map<String, dynamic>;

/// settings.json 的內容：空的當成 {}；讀不懂或最外層不是物件時是 null。
JsonObject? parseSettings(String text) {
  if (text.trim().isEmpty) return {};
  try {
    final value = jsonDecode(text);
    return value is Map ? value.cast<String, dynamic>() : null;
  } on FormatException {
    return null;
  }
}

/// 照路徑讀一個值（`['env', 'ANTHROPIC_BASE_URL']`）。
Object? getPath(JsonObject object, List<String> path) {
  Object? node = object;
  for (final key in path) {
    if (node is! Map) return null;
    node = node[key];
  }
  return node;
}

/// 照路徑讀一個字串值（數字、布林也轉成字串）；沒有是空字串。
String getText(JsonObject object, List<String> path) {
  final value = getPath(object, path);
  return value is String || value is num || value is bool ? '$value' : '';
}

/// 寫一個值，或拿掉（null、空字串）；拿掉後空了的上一層物件也拿掉（env、permissions）。傳回新的物件，不改原來的；
/// 其他的鍵與順序照舊。
JsonObject setPath(JsonObject object, List<String> path, Object? value) {
  final key = path.first;
  final rest = path.sublist(1);
  final next = JsonObject.of(object);
  if (rest.isEmpty) {
    if (value == null || value == '') {
      next.remove(key);
    } else {
      next[key] = value;
    }
    return next;
  }
  final current = object[key];
  final child = setPath(current is Map ? current.cast<String, dynamic>() : {}, rest, value);
  if (child.isNotEmpty) {
    next[key] = child;
  } else {
    next.remove(key);
  }
  return next;
}

/// 寫回去的文字：兩格縮排，最後換行（JSON.stringify(…, null, 2)）。
String settingsText(JsonObject object) => '${const JsonEncoder.withIndent('  ').convert(object)}\n';

// ---------------------------------------------------------------------------------------------------------------------
// config.toml：只改最上層的幾個鍵（一行一個），其餘的行、註解與排版都不動（agentNative.ts 的 tomlTop、withTomlTop）。

final _table = RegExp(r'^\s*\[');

/// config.toml 第一個 `[表格]` 之前是最上層。
int _topEnd(List<String> lines) {
  final index = lines.indexWhere(_table.hasMatch);
  return index < 0 ? lines.length : index;
}

RegExp _keyPattern(String key) => RegExp('^\\s*${RegExp.escape(key)}\\s*=');

final _doubleQuoted = RegExp(r'^"((?:[^"\\]|\\.)*)"');
final _singleQuoted = RegExp(r"^'([^']*)'");

/// config.toml 最上層一個鍵的值（只認一行的字串、數字、布林）；沒有是空字串。
String tomlTop(String text, String key) {
  final lines = text.split('\n');
  final pattern = _keyPattern(key);
  final line = lines.take(_topEnd(lines)).where(pattern.hasMatch).firstOrNull;
  if (line == null) return '';
  final raw = line.substring(line.indexOf('=') + 1).trim();
  final quoted = _doubleQuoted.firstMatch(raw);
  if (quoted != null) {
    try {
      return jsonDecode('"${quoted[1]}"') as String;
    } on FormatException {
      return quoted[1]!;
    }
  }
  final single = _singleQuoted.firstMatch(raw);
  if (single != null) return single[1]!;
  return raw.split('#').first.trim();
}

/// 改 config.toml 最上層的一個鍵：有那一行就換掉值，沒有就加在最上層最後（第一個表格之前），null 或空字串就拿掉那一行。
/// 其他的行、註解與排版都不動。
String withTomlTop(String text, String key, String? value) {
  final lines = text.split('\n');
  final end = _topEnd(lines);
  final index = lines.take(end).toList().indexWhere(_keyPattern(key).hasMatch);
  final line = '$key = ${jsonEncode(value ?? '')}';
  if (value == null || value.isEmpty) {
    if (index >= 0) lines.removeAt(index);
    return lines.join('\n');
  }
  if (index >= 0) {
    lines[index] = line;
    return lines.join('\n');
  }
  // 加在最上層最後一個有內容的行後面（空行留給表格之前）。
  var at = end;
  while (at > 0 && lines[at - 1].trim().isEmpty) {
    at -= 1;
  }
  lines.insert(at, line);
  // 原本是空檔：最後補個換行。
  return text.trim().isNotEmpty ? lines.join('\n') : '$line\n';
}

/// 改 config.toml 最上層的一個整數鍵（不加引號，如 `model_context_window = 500000`）；null 或非正數時移除該行。
String withTomlTopInt(String text, String key, int? value) {
  final lines = text.split('\n');
  final end = _topEnd(lines);
  final index = lines.take(end).toList().indexWhere(_keyPattern(key).hasMatch);
  if (value == null || value <= 0) {
    if (index >= 0) lines.removeAt(index);
    return lines.join('\n');
  }
  final line = '$key = $value';
  if (index >= 0) {
    lines[index] = line;
    return lines.join('\n');
  }
  var at = end;
  while (at > 0 && lines[at - 1].trim().isEmpty) {
    at -= 1;
  }
  lines.insert(at, line);
  return text.trim().isNotEmpty ? lines.join('\n') : '$line\n';
}
