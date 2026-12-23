// 語言轉換插件存在伺服器上的設定（plugin-data/lang-convert/settings.json）怎麼讀、怎麼寫：對應
// plugins/default/lang-convert/src/zhtw/settings.ts（每一項的 parse、serialize）、variants.ts（寫法清單）與 main.ts 的設定頁
// 摘要。伺服器上存的是網頁端 localStorage 的原字（`{settings: {pair, style, preview, convertOnSend, personal, picks}}`，
// 跟預設一樣的不存），手機與電腦共用；App 照同一套原字讀寫，網頁端讀得懂。
import 'dart:convert';

/// 一種寫法（variants.ts 的 Variant）：設定裡的名稱、按鈕與提示裡的短名稱。
typedef ZhVariant = ({String id, String label, String short});

/// 支援的寫法：簡體、繁體（臺灣用語、香港、OpenCC 標準）與日文新字體。
const zhVariants = <ZhVariant>[
  (id: 'cn', label: '简体中文', short: '简体'),
  (id: 'tw', label: '繁体中文（台湾用语）', short: '繁体'),
  (id: 'hk', label: '繁体中文（香港）', short: '港式繁体'),
  (id: 't', label: '繁体中文（OpenCC 标准）', short: '标准繁体'),
  (id: 'jp', label: '日文新字体', short: '日文新字体'),
];

ZhVariant zhVariant(String id) => zhVariants.firstWhere((item) => item.id == id, orElse: () => zhVariants.first);

bool _isVariant(Object? id) => zhVariants.any((item) => item.id == id);

/// 轉換方向：來源與目標各一種寫法。
typedef ZhPair = ({String from, String to});

const defaultZhPair = (from: 'cn', to: 'tw');

/// 簡體轉臺灣用語：寫法、預覽點選、個人詞庫都只在這個方向。
bool isTaiwanPair(ZhPair pair) => pair.from == 'cn' && pair.to == 'tw';

Object? _json(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  try {
    return jsonDecode(raw);
  } catch (_) {
    return null;
  }
}

ZhPair parsePair(String? raw) {
  final value = _json(raw);
  if (value is Map && _isVariant(value['from']) && _isVariant(value['to']) && value['from'] != value['to']) {
    return (from: value['from'] as String, to: value['to'] as String);
  }
  return defaultZhPair;
}

String? encodePair(ZhPair pair) => pair == defaultZhPair ? null : jsonEncode({'from': pair.from, 'to': pair.to});

/// 寫法：日常（台、優化、打開，預設）或正式（臺、最佳化、開啟）。
const zhStyles = [('everyday', '日常', '台、優化、打開'), ('formal', '正式', '臺、最佳化、開啟')];

String parseStyle(String? raw) => raw == 'formal' ? 'formal' : 'everyday';

String? encodeStyle(String style) => style == 'formal' ? 'formal' : null;

/// 同步預覽（新安裝預設關閉；明確存 '1' 為開、'0' 為關）。
bool parsePreview(String? raw, {bool fallback = false}) => switch (raw) {
  '1' => true,
  '0' => false,
  _ => fallback,
};

/// 明確存 '1' 或 '0'（舊用戶端照 `raw != '0'` 讀，兩種寫法都讀得懂）。
String encodePreview(bool on) => on ? '1' : '0';

/// 從伺服器設定 Map 解析同步預覽：只保留明確存過的選擇。存過 `'1'` 為開、`'0'` 為關；從未存過（伺服器尚無 `settings.json`、
/// 或有設定但沒有 `preview` 鍵）一律關閉，與全新安裝相同。舊版用戶端開啟預覽時會移除 `preview` 鍵，這種設定也照關閉處理
/// （與從未存過分不出來）。
bool resolvePreviewSetting(Map<Object?, Object?>? settings) => switch (settings?['preview']) {
  final String raw => parsePreview(raw),
  _ => false,
};

/// 「发送前自动转换」的預設：Claude Code、Codex 各一個（預設都關；終端從不自動轉換）。
typedef SendDefaults = ({bool claude, bool codex});

SendDefaults parseSendDefaults(String? raw) {
  final value = _json(raw);
  return value is Map
      ? (claude: value['claude'] == true, codex: value['codex'] == true)
      : (claude: false, codex: false);
}

String? encodeSendDefaults(SendDefaults value) =>
    value.claude || value.codex ? jsonEncode({'claude': value.claude, 'codex': value.codex}) : null;

/// 個人詞庫：簡體原文 → 寫法，照加入的順序。
List<(String, String)> parsePersonal(String? raw) {
  final value = _json(raw);
  if (value is! List) return const [];
  final words = <String, String>{};
  for (final pair in value) {
    if (pair is List && pair.length >= 2 && pair[0] is String && pair[1] is String && (pair[0] as String).isNotEmpty) {
      words[pair[0] as String] = pair[1] as String;
    }
  }
  return [for (final MapEntry(:key, :value) in words.entries) (key, value)];
}

String? encodePersonal(List<(String, String)> words) => words.isEmpty
    ? null
    : jsonEncode([
        for (final (source, text) in words) [source, text],
      ]);

/// 設定頁裡的幾項（網頁端 registerPage 的 drafts 與 items）：伺服器上的鍵、設定頁上那一列。
enum ZhSetting {
  pair('pair', 'zhtw-pair'),
  convertOnSend('convertOnSend', 'zhtw-auto'),
  style('style', 'zhtw-style'),
  preview('preview', 'zhtw-preview'),
  personal('personal', 'zhtw-dict');

  const ZhSetting(this.key, this.item);

  /// 伺服器上的鍵。
  final String key;

  /// 設定頁上那一列（改過的標出來；搜尋設定時跳到這裡）。
  final String item;
}

/// 設定頁的值（都是解開的）。
class ZhSettingValues {
  const ZhSettingValues({
    this.pair = defaultZhPair,
    this.convertOnSend = (claude: false, codex: false),
    this.style = 'everyday',
    this.preview = false,
    this.personal = const [],
  });

  /// 解開伺服器上的那一份（null 是全新未存過；同步預覽只認明確存過的值，見 [resolvePreviewSetting]）。
  factory ZhSettingValues.fromServer(Map<String, dynamic>? settings) {
    String? raw(ZhSetting setting) => settings?[setting.key] is String ? settings![setting.key] as String : null;
    return ZhSettingValues(
      pair: parsePair(raw(ZhSetting.pair)),
      convertOnSend: parseSendDefaults(raw(ZhSetting.convertOnSend)),
      style: parseStyle(raw(ZhSetting.style)),
      preview: resolvePreviewSetting(settings),
      personal: parsePersonal(raw(ZhSetting.personal)),
    );
  }

  final ZhPair pair;
  final SendDefaults convertOnSend;
  final String style;
  final bool preview;
  final List<(String, String)> personal;

  /// 一項的值（比較草稿與保存的用）。
  Object of(ZhSetting setting) => switch (setting) {
    ZhSetting.pair => pair,
    ZhSetting.convertOnSend => convertOnSend,
    ZhSetting.style => style,
    ZhSetting.preview => preview,
    ZhSetting.personal => personal,
  };

  /// 一項存成的原字（跟預設一樣是 null，不存）。
  String? encode(ZhSetting setting) => switch (setting) {
    ZhSetting.pair => encodePair(pair),
    ZhSetting.convertOnSend => encodeSendDefaults(convertOnSend),
    ZhSetting.style => encodeStyle(style),
    ZhSetting.preview => encodePreview(preview),
    ZhSetting.personal => encodePersonal(personal),
  };

  ZhSettingValues copyWith({
    ZhPair? pair,
    SendDefaults? convertOnSend,
    String? style,
    bool? preview,
    List<(String, String)>? personal,
  }) => ZhSettingValues(
    pair: pair ?? this.pair,
    convertOnSend: convertOnSend ?? this.convertOnSend,
    style: style ?? this.style,
    preview: preview ?? this.preview,
    personal: personal ?? this.personal,
  );
}

/// 兩個值一樣（個人詞庫比內容）。
bool sameZhValue(Object a, Object b) {
  if (a is List<(String, String)> && b is List<(String, String)>) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
  return a == b;
}

/// 保存時要送上伺服器的整份：伺服器上現有的（含設定頁沒有的 picks）換掉改過的幾項；改回預設的拿掉。
/// 若伺服器原本尚未記錄 `preview`，首次保存時一併寫入明確的 `'1'` 或 `'0'`，避免非空設定被誤判為未存過的舊資料。
Map<String, dynamic> mergeZhSettings(Map<String, dynamic>? server, ZhSettingValues next, Iterable<ZhSetting> changed) {
  final merged = {...?server};
  for (final setting in changed) {
    final raw = next.encode(setting);
    if (raw == null) {
      merged.remove(setting.key);
    } else {
      merged[setting.key] = raw;
    }
  }
  if (!merged.containsKey(ZhSetting.preview.key)) {
    merged[ZhSetting.preview.key] = encodePreview(next.preview);
  }
  return merged;
}

/// 設定頁的摘要（main.ts 的 summary）：轉換方向、哪些 CLI 發送前自動轉換、個人詞庫有幾個詞。[agentName] 是 CLI 的名稱。
List<String> zhSettingsSummary(ZhSettingValues values, String Function(String agent) agentName) {
  final auto = [if (values.convertOnSend.claude) 'claude', if (values.convertOnSend.codex) 'codex'];
  return [
    '${zhVariant(values.pair.from).short} → ${zhVariant(values.pair.to).short}',
    auto.isNotEmpty ? '${auto.map(agentName).join('、')} 自动' : '手动转换',
    if (values.personal.isNotEmpty) '${values.personal.length} 个词',
  ];
}

// ---------------------------------------------------------------------------------------------------------------------
// 輸入卡上改的設定（網頁端 settings.ts 的 previewSetting.set、styleSetting.set、addPersonalRule、removePersonalRule、
// recordPick）：伺服器上存的是那一份原字（`{pair, style, preview, convertOnSend, personal, picks}`），這裡換掉其中幾個鍵。

String? _rawOf(Map<String, dynamic>? settings, String key) =>
    settings?[key] is String ? settings![key] as String : null;

/// 換掉一個鍵的原字（null 是跟預設一樣，拿掉）。
Map<String, dynamic> withZhRaw(Map<String, dynamic>? settings, String key, String? raw) {
  final next = {...?settings};
  if (raw == null) {
    next.remove(key);
  } else {
    next[key] = raw;
  }
  return next;
}

/// 點選紀錄：原文 → 寫法 → 選了幾次（同一個詞第二次選同一種寫法時提議加進個人詞庫）。
Map<String, Map<String, int>> parsePicks(String? raw) {
  final value = _json(raw);
  if (value is! Map) return {};
  return {
    for (final MapEntry(:key, :value) in value.entries)
      if (key is String && value is Map)
        key: {
          for (final MapEntry(key: text, value: count) in value.entries)
            if (text is String && count is num) text: count.toInt(),
        },
  };
}

String? encodePicks(Map<String, Map<String, int>> picks) => picks.isEmpty ? null : jsonEncode(picks);

/// 記下「原文選了某個非預設的寫法」：新的那一份與這是第幾次（網頁端的 recordPick）。
({Map<String, dynamic> settings, int count}) withZhPick(Map<String, dynamic>? settings, String source, String text) {
  final picks = parsePicks(_rawOf(settings, 'picks'));
  final count = (picks[source]?[text] ?? 0) + 1;
  picks[source] = {...?picks[source], text: count};
  return (settings: withZhRaw(settings, 'picks', encodePicks(picks)), count: count);
}

/// 個人詞庫加一個詞（[text] 是寫法）或拿掉一個詞（[text] 是 null）；加的詞已經在了就換掉寫法、留在原位。
Map<String, dynamic> withZhPersonal(Map<String, dynamic>? settings, String source, String? text) {
  final words = {for (final (from, to) in parsePersonal(_rawOf(settings, 'personal'))) from: to};
  if (text == null) {
    if (words.remove(source) == null) return {...?settings};
  } else {
    words[source] = text;
  }
  return withZhRaw(
    settings,
    'personal',
    encodePersonal([for (final MapEntry(:key, :value) in words.entries) (key, value)]),
  );
}
