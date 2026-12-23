// 使用者輸入的伺服器網址。網頁端不用填（它就是那台後端給的頁面），原生 App 要填。

/// 整理成 API 用的根（`http://主機:埠`，結尾沒有斜線）。寫錯時丟出 [FormatException]，訊息給使用者看。
///
/// - 沒寫協定的：IP、`localhost`、帶連接埠的當成 `http://`（Tailscale、區域網路多半沒有憑證），其他網域當成 `https://`。
/// - 貼上整個網址的（結尾帶 `/`、`/api/v1`、頁面的路徑、`#/pair/…`）只留到主機與連接埠。
String normalizeAddress(String input) {
  final text = input.trim();
  if (text.isEmpty) throw const FormatException('请输入网址');
  if (RegExp(r'\s').hasMatch(text)) throw const FormatException('网址不能包含空格');
  final split = text.indexOf('://');
  final scheme = split < 0 ? '' : text.substring(0, split).toLowerCase();
  final rest = split < 0 ? text : text.substring(split + 3);
  final authority = rest.split(RegExp(r'[/?#]')).first;
  // 「使用者:密碼@主機」不支援：憑據另外填。
  if (authority.isEmpty || authority.contains('@')) throw const FormatException('网址格式有误，例如 http://100.64.0.1:3001');
  final String resolved;
  switch (scheme) {
    case 'http' || 'https':
      resolved = scheme;
    case '':
      resolved = _plain(authority) ? 'http' : 'https';
    default:
      throw const FormatException('网址需以 http:// 或 https:// 开头');
  }
  return '$resolved://${authority.toLowerCase()}';
}

/// 沒寫協定時當成沒有憑證的：IPv4、`[IPv6]`、`localhost`，或寫了連接埠。
bool _plain(String authority) {
  final colon = authority.lastIndexOf(':');
  final hasPort = colon > 0 && RegExp(r'^\d+$').hasMatch(authority.substring(colon + 1));
  final host = hasPort ? authority.substring(0, colon) : authority;
  return hasPort ||
      host.toLowerCase() == 'localhost' ||
      host.startsWith('[') ||
      (host.contains('.') && host.split('.').every((part) => int.tryParse(part) != null && int.parse(part) < 256));
}

/// 網址裡的主機與連接埠（給人看的）。
String hostOf(String address) {
  final split = address.indexOf('://');
  return (split < 0 ? address : address.substring(split + 3)).split('/').first;
}

/// 網頁版管理執行內核的同源位址與 API 路徑前綴（含部署子路徑，排除 `/servers/{id}/api/…`）。
///
/// 例如：
/// - `https://host:3001/` → `(origin: 'https://host:3001', base: '/api/v1')`
/// - `https://host/tap/index.html#/settings` → `(origin: 'https://host', base: '/tap/api/v1')`
/// - `https://host/tap/servers/b2/api/v1` → `(origin: 'https://host', base: '/tap/api/v1')`
({String origin, String base})? webCoreOriginApi(Uri? page) {
  if (page == null || !page.hasScheme || page.host.isEmpty) return null;
  final scheme = page.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  final rawSegments = page.pathSegments.where((s) => s.isNotEmpty).toList();
  // 頁面若落在具體檔名（如 index.html），移除最後一段檔名再算部署子路徑。
  if (rawSegments.isNotEmpty && rawSegments.last.contains('.')) {
    rawSegments.removeLast();
  }
  final prefix = <String>[];
  for (var i = 0; i < rawSegments.length; i++) {
    final segment = rawSegments[i];
    final decoded = _decodeSegment(segment).toLowerCase();
    if (decoded == '.' || decoded == '..' || decoded.contains('/') || decoded.contains('\\')) {
      return null;
    }
    if (decoded == 'servers' || decoded == 'manage') break;
    if (decoded == 'api' && (i + 1 >= rawSegments.length || _decodeSegment(rawSegments[i + 1]).toLowerCase() == 'v1')) {
      break;
    }
    prefix.add(segment);
  }
  final base = prefix.isEmpty ? '/api/v1' : '/${prefix.join('/')}/api/v1';
  if (!isDirectCoreApiBase(base)) return null;
  return (origin: page.origin.toLowerCase(), base: base);
}

/// 判斷 API 路徑前綴是否為直連 Core 的根接口（`/api/v1` 或 `<子路徑>/api/v1`），明確排除中轉 `/servers/{id}/api/…` 與異常路徑。
bool isDirectCoreApiBase(String base) {
  final trimmed = base.trim();
  if (!trimmed.startsWith('/') || trimmed.contains('?') || trimmed.contains('#') || trimmed.contains('\\')) {
    return false;
  }
  final segments = trimmed.split('/').where((s) => s.isNotEmpty).toList();
  if (segments.length < 2) return false;
  final decoded = <String>[];
  for (final segment in segments) {
    final value = _decodeSegment(segment).toLowerCase();
    if (value.isEmpty || value == '.' || value == '..' || value.contains('/') || value.contains('\\')) {
      return false;
    }
    if (value == 'servers') return false;
    decoded.add(value);
  }
  return decoded[decoded.length - 2] == 'api' && decoded.last == 'v1';
}

/// 判斷伺服器連線位址是否與指定網頁 [origin] 同源；空位址視為網頁預設同源。
bool isSameWebOrigin(String address, String origin) {
  final trimmed = address.trim();
  if (trimmed.isEmpty) return true;
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) return false;
  final scheme = parsed.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return false;
  return parsed.origin.toLowerCase() == origin.toLowerCase();
}

String _decodeSegment(String segment) {
  try {
    // 反覆解碼以防雙重編碼繞過 `/servers/` 檢查。
    var current = segment;
    for (var i = 0; i < 3; i++) {
      final next = Uri.decodeComponent(current);
      if (next == current) break;
      current = next;
    }
    return current;
  } on ArgumentError {
    return segment;
  }
}
