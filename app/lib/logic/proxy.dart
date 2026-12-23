// 原生端 HTTP 與 WebSocket 的代理判斷：只用純 Dart（不匯入 Flutter 與 dart:io），供用戶端連線層、Windows 自更新與
// Windows 本機服務（可單獨 dart compile exe）共用。
// - 本機回環、.local（mDNS）、RFC 1918 區域網、鏈路本地與 Tailscale／WireGuard（CGNAT 100.64.0.0/10 與 ULA fc00::/7）
//   一律直連（DIRECT），避免開啟系統或環境代理（Clash、Surge、V2Ray 等）時把連往本機或內網執行內核的請求與 WebSocket 送進代理。
// - 外部網址依環境變數（http_proxy／https_proxy／all_proxy 與 no_proxy，大小寫不敏感）決定是否走 HTTP 代理；dart:io 的
//   HttpClient 僅支援 HTTP 代理（PROXY host:port），遇到 socks* 等不支援的協定時退回直連，不產生無效設定。
import 'dart:typed_data';

/// 判斷 [uri] 是否應繞過代理直接連線（內建本機／區域網／Tailscale 位址，或符合 [noProxy] 規則）。
bool shouldBypassProxy(Uri uri, {String? noProxy}) {
  final host = _normalizeHost(uri.host);
  if (host.isEmpty) return true;
  if (host == 'localhost' || host.endsWith('.localhost') || host.endsWith('.local')) return true;

  final ipv4 = _tryParseIPv4(host);
  if (ipv4 != null && _isBypassIPv4(ipv4)) return true;

  final ipv6 = ipv4 == null ? _tryParseIPv6(host) : null;
  final mappedIpv4 = ipv6 != null ? _extractMappedIPv4(ipv6) : null;
  if (ipv6 != null && _isBypassIPv6(ipv6, mappedIpv4)) return true;

  if (noProxy == null || noProxy.trim().isEmpty) return false;
  final effectiveIpv4 = ipv4 ?? mappedIpv4;
  final targetPort = _effectivePort(uri);
  for (final rawEntry in noProxy.split(',')) {
    final entry = rawEntry.trim();
    if (entry.isEmpty) continue;
    if (_matchesNoProxyEntry(entry, host: host, targetPort: targetPort, ipv4: effectiveIpv4, ipv6: ipv6)) {
      return true;
    }
  }
  return false;
}

/// 依 [environment] 的代理環境變數回傳 `dart:io` `HttpClient.findProxy` 格式（`'DIRECT'` 或 `'PROXY ...'`）。
String resolveProxyForUri(Uri uri, Map<String, String> environment) {
  final noProxy = _lookupEnv(environment, 'no_proxy', 'NO_PROXY');
  if (shouldBypassProxy(uri, noProxy: noProxy)) return 'DIRECT';

  final String? rawProxy;
  switch (uri.scheme.toLowerCase()) {
    case 'https' || 'wss':
      rawProxy =
          _lookupEnv(environment, 'https_proxy', 'HTTPS_PROXY') ?? _lookupEnv(environment, 'all_proxy', 'ALL_PROXY');
    case 'http' || 'ws':
      rawProxy =
          _lookupEnv(environment, 'http_proxy', 'HTTP_PROXY') ?? _lookupEnv(environment, 'all_proxy', 'ALL_PROXY');
    default:
      return 'DIRECT';
  }
  if (rawProxy == null) return 'DIRECT';
  return _formatProxyDirective(rawProxy);
}

String _normalizeHost(String raw) {
  var host = raw.trim();
  if (host.startsWith('[') && host.endsWith(']') && host.length >= 2) {
    host = host.substring(1, host.length - 1);
  }
  final percent = host.indexOf('%');
  if (percent >= 0) {
    host = host.substring(0, percent);
  }
  while (host.endsWith('.')) {
    host = host.substring(0, host.length - 1);
  }
  return host.toLowerCase();
}

Uint8List? _tryParseIPv4(String host) {
  if (!host.contains('.') || host.contains(':')) return null;
  try {
    return Uint8List.fromList(Uri.parseIPv4Address(host));
  } on FormatException {
    return null;
  }
}

Uint8List? _tryParseIPv6(String host) {
  if (!host.contains(':')) return null;
  try {
    return Uint8List.fromList(Uri.parseIPv6Address(host));
  } on FormatException {
    return null;
  }
}

bool _isBypassIPv4(Uint8List ip) {
  final b0 = ip[0];
  final b1 = ip[1];
  // 127.0.0.0/8（回環）、0.0.0.0/8（未指定）、10.0.0.0/8（RFC 1918 區域網）
  if (b0 == 127 || b0 == 0 || b0 == 10) return true;
  // 172.16.0.0/12（172.16.0.0 – 172.31.255.255，RFC 1918 區域網）
  if (b0 == 172 && (b1 & 0xF0) == 16) return true;
  // 192.168.0.0/16（RFC 1918 區域網）
  if (b0 == 192 && b1 == 168) return true;
  // 169.254.0.0/16（鏈路本地）
  if (b0 == 169 && b1 == 254) return true;
  // 100.64.0.0/10（100.64.0.0 – 100.127.255.255，Tailscale／WireGuard CGNAT RFC 6598）
  if (b0 == 100 && (b1 & 0xC0) == 64) return true;
  return false;
}

Uint8List? _extractMappedIPv4(Uint8List ipv6) {
  for (var i = 0; i < 10; i++) {
    if (ipv6[i] != 0) return null;
  }
  if (ipv6[10] != 0xFF || ipv6[11] != 0xFF) return null;
  return Uint8List.sublistView(ipv6, 12, 16);
}

bool _isBypassIPv6(Uint8List ipv6, Uint8List? mappedIpv4) {
  if (mappedIpv4 != null) return _isBypassIPv4(mappedIpv4);
  // ::（未指定）或 ::1（回環）
  var zeroPrefix = true;
  for (var i = 0; i < 15; i++) {
    if (ipv6[i] != 0) {
      zeroPrefix = false;
      break;
    }
  }
  if (zeroPrefix && (ipv6[15] == 0 || ipv6[15] == 1)) return true;
  // fe80::/10（鏈路本地）
  if (ipv6[0] == 0xFE && (ipv6[1] & 0xC0) == 0x80) return true;
  // fc00::/7（fc00:: – fdff::，RFC 4193 ULA，含 Tailscale IPv6 fd7a:115c:a1e0::/48）
  if ((ipv6[0] & 0xFE) == 0xFC) return true;
  return false;
}

int? _defaultPortForScheme(String scheme) => switch (scheme.toLowerCase()) {
  'http' || 'ws' => 80,
  'https' || 'wss' => 443,
  _ => null,
};

int? _effectivePort(Uri uri) => uri.hasPort ? uri.port : _defaultPortForScheme(uri.scheme);

/// 逐位元組比對 CIDR 前綴，每次位移不超過 7 位元，避免 dart2js 32 位元位移限制。
bool _matchesCidr(Uint8List address, Uint8List network, int prefixBits) {
  final fullBytes = prefixBits ~/ 8;
  final remBits = prefixBits % 8;
  for (var i = 0; i < fullBytes; i++) {
    if (address[i] != network[i]) return false;
  }
  if (remBits > 0) {
    final mask = (0xFF << (8 - remBits)) & 0xFF;
    if ((address[fullBytes] & mask) != (network[fullBytes] & mask)) return false;
  }
  return true;
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _matchesWildcard(String host, String pattern) {
  final escaped = StringBuffer('^');
  for (var i = 0; i < pattern.length; i++) {
    final ch = pattern[i];
    if (ch == '*') {
      escaped.write('.*');
    } else if (r'\.^$+()[]{}|?'.contains(ch)) {
      escaped
        ..write(r'\')
        ..write(ch);
    } else {
      escaped.write(ch);
    }
  }
  escaped.write(r'$');
  return RegExp(escaped.toString()).hasMatch(host);
}

(String, int?)? _splitHostAndPort(String entry) {
  if (entry.startsWith('[')) {
    final close = entry.indexOf(']');
    if (close < 0) return null;
    final hostPart = entry.substring(1, close);
    final rest = entry.substring(close + 1).trim();
    if (rest.isEmpty) return (hostPart, null);
    if (!rest.startsWith(':')) return null;
    final port = _parsePort(rest.substring(1));
    return port == null ? null : (hostPart, port);
  }
  final firstColon = entry.indexOf(':');
  if (firstColon < 0) return (entry, null);
  // 含兩個以上冒號且未加方括號的是純 IPv6 字面值（如 ::1、2001:db8::1），不拆埠號。
  if (entry.indexOf(':', firstColon + 1) >= 0) return (entry, null);
  final hostPart = entry.substring(0, firstColon);
  final port = _parsePort(entry.substring(firstColon + 1));
  return port == null ? null : (hostPart, port);
}

int? _parsePort(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final port = int.tryParse(trimmed);
  if (port == null || port <= 0 || port > 65535) return null;
  return port;
}

bool _matchesNoProxyEntry(
  String entry, {
  required String host,
  required int? targetPort,
  required Uint8List? ipv4,
  required Uint8List? ipv6,
}) {
  if (entry == '*') return true;

  final slash = entry.indexOf('/');
  if (slash >= 0) {
    if (entry.indexOf('/', slash + 1) >= 0) return false;
    final prefix = int.tryParse(entry.substring(slash + 1).trim());
    if (prefix == null) return false;
    final netHost = _normalizeHost(entry.substring(0, slash));
    if (netHost.isEmpty) return false;
    final net4 = _tryParseIPv4(netHost);
    if (net4 != null) {
      if (prefix < 0 || prefix > 32 || ipv4 == null) return false;
      return _matchesCidr(ipv4, net4, prefix);
    }
    final net6 = _tryParseIPv6(netHost);
    if (net6 != null) {
      if (prefix < 0 || prefix > 128 || ipv6 == null) return false;
      return _matchesCidr(ipv6, net6, prefix);
    }
    return false;
  }

  final parsed = _splitHostAndPort(entry);
  if (parsed == null) return false;
  final (rawPattern, entryPort) = parsed;
  if (entryPort != null && targetPort != entryPort) return false;

  var pattern = _normalizeHost(rawPattern);
  if (pattern.isEmpty) return false;
  if (pattern == '*') return true;
  if (pattern.contains('*')) return _matchesWildcard(host, pattern);

  final patternIpv4 = _tryParseIPv4(pattern);
  if (patternIpv4 != null) {
    return ipv4 != null && _bytesEqual(ipv4, patternIpv4);
  }
  final patternIpv6 = _tryParseIPv6(pattern);
  if (patternIpv6 != null) {
    if (ipv6 != null && _bytesEqual(ipv6, patternIpv6)) return true;
    final patternMapped = _extractMappedIPv4(patternIpv6);
    return patternMapped != null && ipv4 != null && _bytesEqual(ipv4, patternMapped);
  }

  while (pattern.startsWith('.')) {
    pattern = pattern.substring(1);
  }
  if (pattern.isEmpty) return false;
  return host == pattern ||
      (host.length > pattern.length &&
          host.endsWith(pattern) &&
          host.codeUnitAt(host.length - pattern.length - 1) == 0x2e);
}

String? _lookupEnv(Map<String, String> environment, String lower, String upper) {
  final lowerVal = environment[lower];
  if (lowerVal != null && lowerVal.trim().isNotEmpty) return lowerVal;
  final upperVal = environment[upper];
  if (upperVal != null && upperVal.trim().isNotEmpty) return upperVal;
  for (final entry in environment.entries) {
    if (entry.key.toLowerCase() == lower && entry.value.trim().isNotEmpty) {
      return entry.value;
    }
  }
  return null;
}

String _formatProxyDirective(String rawProxy) {
  final trimmed = rawProxy.trim();
  if (trimmed.isEmpty) return 'DIRECT';
  final candidate = trimmed.contains('://') ? trimmed : 'http://$trimmed';
  final Uri parsed;
  try {
    parsed = Uri.parse(candidate);
  } on FormatException {
    return 'DIRECT';
  }
  if (!parsed.hasAuthority || parsed.host.isEmpty) return 'DIRECT';
  final scheme = parsed.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return 'DIRECT';
  final port = parsed.hasPort ? parsed.port : (scheme == 'https' ? 443 : 80);
  if (port <= 0 || port > 65535) return 'DIRECT';
  final rawHost = parsed.host;
  final host = !rawHost.startsWith('[') && rawHost.contains(':') ? '[$rawHost]' : rawHost;
  final userInfo = parsed.userInfo;
  if (userInfo.isNotEmpty) {
    final colon = userInfo.indexOf(':');
    if (colon > 0 && colon < userInfo.length - 1) {
      return 'PROXY $userInfo@$host:$port';
    }
  }
  return 'PROXY $host:$port';
}
