// 掃碼登入的網址：
// 1. 既有舊版 QR：已登入的裝置在「设备与登录 → 扫码登录新设备」畫的二維碼 `<那台的網址>/#/pair/<32位配對碼>`，
//    維持 [PairLink]、[pairCodeFromFragment]、[pairLinkOf] 原有行為不變。
// 2. 版本化 App link：
//    格式固定 `tapcode://pair#<base64url(UTF-8 JSON)>`，無填充，完整網址最長 1024 bytes；
//    JSON 為 `{schemaVersion:1, backendId, route:"nearby"|"tailnet", authority, code, expiresAt, spkiSha256?}`，
//    `expiresAt` 為 Unix 毫秒，拒絕重複鍵與未知／非法型別，忽略未知選填鍵。
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../api/address.dart';
import 'nearby_fingerprint.dart';

/// 掃到的配對網址：那台的網址（整理成 API 用的根，見 [normalizeAddress]）與配對碼（32 位的長碼）。
typedef PairLink = ({String address, String code});

/// 掃碼後結合目前網址輸入框的解析結果：
/// - [preservedUserAddress]：二維碼為本機迴環地址，已保留使用者預先輸入的非迴環地址；
/// - [needsLanAddress]：二維碼為本機迴環地址且目前未填有效非迴環地址，應填入配對碼並引導補充區域網或 Tailscale 地址。
typedef ResolvedPairTarget = ({
  String address,
  String code,
  bool preservedUserAddress,
  bool needsLanAddress,
});

/// 掃到含本機迴環地址（`127.0.0.1` 等）的二維碼，且目前未填有效遠端地址時的提示文案。
const scannedLoopbackNeedsLanMessage =
    '二维码中的地址为本机回环地址（127.0.0.1），配对码已填入，请输入目标服务器的局域网或 Tailscale 地址。';

final _pairFragment = RegExp(r'^/pair/([0-9a-f]{32})$');
final _longCode = RegExp(r'^[0-9a-f]{32}$');
final _backendIdPattern = RegExp(r'^[A-Za-z0-9._:-]{1,128}$');
final _base64UrlNoPad = RegExp(r'^[A-Za-z0-9_-]+$');
final _hostLabelPattern = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
final _allNumericHostPattern = RegExp(r'^\d+(?:\.\d+)*$');
final _ipv4Pattern = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$');
final _controlChars = RegExp(r'[\x00-\x1f\x7f]');

/// 第 8.4 節定案：完整 App link 網址最大 UTF-8 位元組長度。
const maxPairingAppLinkBytes = 1024;

/// 目前支援的 App link 結構版本號。
const pairingAppLinkSchemaVersion = 1;

/// 合法 Unix 毫秒上限（13 位以內，避免 DateTime.fromMillisecondsSinceEpoch 丟出 RangeError）。
const _maxExpiresAtMs = 9999999999999;

/// 網址 # 後面的配對碼（`/pair/<配對碼>`）；不是配對網址時是 null。對應 pairing.ts 的 pairingCodeFromHash（傳 # 後面的部分）。
String? pairCodeFromFragment(String fragment) => _pairFragment.firstMatch(fragment)?.group(1);

/// 二維碼的內容是 Tap-Code 的配對網址時傳回網址與配對碼；其他的（別的網站、只有網址、寫錯的）是 null。
PairLink? pairLinkOf(String text) {
  final trimmed = text.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) return null;
  final code = pairCodeFromFragment(uri.fragment);
  if (code == null) return null;
  try {
    return (address: normalizeAddress(trimmed), code: code);
  } on FormatException {
    return null;
  }
}

/// 判斷輸入的網址或 `host[:port]` 是否指向本機迴環地址（`127.0.0.0/8`、`localhost`、`*.localhost`、`::1`、`[::1]`、`::ffff:127.*`）。
bool isLoopbackHost(String input) {
  final trimmed = input.trim();
  if (trimmed.isEmpty) return false;
  String authority;
  final schemeSplit = trimmed.indexOf('://');
  if (schemeSplit >= 0) {
    authority = trimmed.substring(schemeSplit + 3).split(RegExp(r'[/?#]')).first;
  } else {
    authority = trimmed.split(RegExp(r'[/?#]')).first;
  }
  if (authority.isEmpty || authority.contains('@')) return false;

  String host;
  if (authority.startsWith('[')) {
    final close = authority.indexOf(']');
    if (close <= 1) return false;
    host = authority.substring(1, close);
  } else {
    final firstColon = authority.indexOf(':');
    final lastColon = authority.lastIndexOf(':');
    if (firstColon != lastColon) {
      // 未加方括號的裸 IPv6 字面量（例如 `::1`）。
      host = authority;
    } else if (firstColon > 0) {
      host = authority.substring(0, firstColon);
    } else {
      host = authority;
    }
  }

  final lowered = host.toLowerCase();
  if (lowered.isEmpty) return false;
  final unzoned = lowered.contains('%') ? lowered.substring(0, lowered.indexOf('%')) : lowered;
  final cleanHost = unzoned.endsWith('.') ? unzoned.substring(0, unzoned.length - 1) : unzoned;
  if (cleanHost == 'localhost' || cleanHost.endsWith('.localhost')) return true;

  if (_ipv4Pattern.hasMatch(cleanHost)) {
    try {
      final bytes = Uri.parseIPv4Address(cleanHost);
      return bytes[0] == 127;
    } on FormatException {
      return false;
    }
  }

  if (cleanHost.contains(':')) {
    try {
      final bytes = Uri.parseIPv6Address(cleanHost);
      final first10Zero = bytes.take(10).every((b) => b == 0);
      final first15Zero =
          first10Zero && bytes[10] == 0 && bytes[11] == 0 && bytes[12] == 0 && bytes[13] == 0 && bytes[14] == 0;
      if (first15Zero && bytes[15] == 1) return true;
      if (first10Zero && bytes[10] == 0xff && bytes[11] == 0xff && bytes[12] == 127) return true;
      return false;
    } on FormatException {
      return false;
    }
  }

  return false;
}

/// 解析手動輸入或掃碼填入的配對碼：
/// - 8 位短碼轉為大寫回傳；
/// - 32 位十六進位長碼轉為小寫回傳；
/// - 其他長度或格式不符回傳 null。
String? resolvePairingCodeInput(String raw) {
  final stripped = raw.replaceAll(RegExp(r'[\s-]'), '');
  if (stripped.length == 32 && _longCode.hasMatch(stripped.toLowerCase())) {
    return stripped.toLowerCase();
  }
  if (stripped.length == 8) {
    return stripped.toUpperCase();
  }
  return null;
}

/// 掃到舊版配對二維碼時，防止二維碼中的 `127.0.0.1` 覆寫使用者已輸入的區域網／Tailscale 地址，
/// 或在空白輸入下盲目對本機迴環地址發起配對重試：
/// - 若 `scanned.address` 為迴環地址，且 `currentInput` 已填非迴環有效地址：保留正規化後的 `currentInput`；
/// - 若 `scanned.address` 為迴環地址，且 `currentInput` 為空或同為迴環／無效地址：回傳 `needsLanAddress: true`；
/// - 若 `scanned.address` 為非迴環地址：正常採用 `scanned.address`。
ResolvedPairTarget resolveScannedPairTarget({required String currentInput, required PairLink scanned}) {
  if (!isLoopbackHost(scanned.address)) {
    return (
      address: scanned.address,
      code: scanned.code,
      preservedUserAddress: false,
      needsLanAddress: false,
    );
  }
  final trimmed = currentInput.trim();
  if (trimmed.isNotEmpty && !isLoopbackHost(trimmed)) {
    try {
      final normalized = normalizeAddress(trimmed);
      if (!isLoopbackHost(normalized)) {
        return (
          address: normalized,
          code: scanned.code,
          preservedUserAddress: true,
          needsLanAddress: false,
        );
      }
    } on FormatException {
      // 使用者目前輸入的網址格式尚不完整，退回提示補齊有效區域網／Tailscale 地址。
    }
  }
  return (
    address: '',
    code: scanned.code,
    preservedUserAddress: false,
    needsLanAddress: true,
  );
}

/// 第 8.4 節定案：版本化 App link 僅允許 nearby 與 tailnet 兩條路由。
enum PairingAppLinkRoute { tailnet, nearby }

/// 通過驗證的 schemaVersion=1 配對 App link。
@immutable
class PairingAppLink {
  const PairingAppLink({
    required this.schemaVersion,
    required this.backendId,
    required this.route,
    required this.host,
    required this.port,
    required this.code,
    required this.expiresAt,
    this.spkiSha256,
  });

  final int schemaVersion;
  final String backendId;
  final PairingAppLinkRoute route;

  /// 正規化後的主機（小寫；IPv6 不含方括號）。
  final String host;

  /// 驗證後的連接埠（1..65535，未寫時預設 443）。
  final int port;

  /// 32 位小寫十六進位一次性長碼。
  final String code;

  /// 過期時刻（UTC，由原配對 Unix 毫秒轉換）。
  final DateTime expiresAt;

  /// 無填充 base64url 的 SPKI SHA-256（`nearby` 路由必填，`tailnet` 不帶 LAN pin）。
  final String? spkiSha256;

  String get formattedHost => host.contains(':') ? '[$host]' : host;

  /// 含埠號的 authority（埠為 443 時省略 `:443`）。
  String get authority => port == 443 ? formattedHost : '$formattedHost:$port';

  /// 明確帶埠的 authority（供附近候選位址比對用）。
  String get explicitAuthority => '$formattedHost:$port';

  /// 對應的 HTTPS 根位址（不降級 HTTP）。
  String get address => 'https://$authority';

  bool isExpiredAt(DateTime now) => !expiresAt.isAfter(now);

  Map<String, Object?> toPayloadJson() => {
    'schemaVersion': schemaVersion,
    'backendId': backendId,
    'route': route.name,
    'authority': route == PairingAppLinkRoute.nearby ? explicitAuthority : authority,
    'code': code,
    'expiresAt': expiresAt.millisecondsSinceEpoch,
    if (spkiSha256 != null) 'spkiSha256': spkiSha256,
  };

  @override
  bool operator ==(Object other) =>
      other is PairingAppLink &&
      other.schemaVersion == schemaVersion &&
      other.backendId == backendId &&
      other.route == route &&
      other.host == host &&
      other.port == port &&
      other.code == code &&
      other.expiresAt == expiresAt &&
      other.spkiSha256 == spkiSha256;

  @override
  int get hashCode => Object.hash(schemaVersion, backendId, route, host, port, code, expiresAt, spkiSha256);
}

/// 依第 8.4 節定案格式將 [PairingAppLink] 編碼為 `tapcode://pair#<base64url(UTF-8 JSON)>`（無填充）。
String encodePairingAppLink(PairingAppLink link, {Map<String, Object?> extra = const {}}) {
  final payload = {...link.toPayloadJson(), ...extra};
  final encoded = base64UrlEncode(utf8.encode(jsonEncode(payload))).replaceAll('=', '');
  return 'tapcode://pair#$encoded';
}

/// 版本化 App link 解析與驗證結果。
@immutable
sealed class PairingAppLinkResult {
  const PairingAppLinkResult();
}

final class PairingAppLinkValid extends PairingAppLinkResult {
  const PairingAppLinkValid(this.link);
  final PairingAppLink link;
}

final class PairingAppLinkExpired extends PairingAppLinkResult {
  const PairingAppLinkExpired(this.expiresAt);
  final DateTime expiresAt;
}

final class PairingAppLinkInvalid extends PairingAppLinkResult {
  const PairingAppLinkInvalid(this.reason);
  final String reason;
}

/// 解析並驗證第 8.4 節定案之 schemaVersion=1 QR App link：`tapcode://pair#<base64url(UTF-8 JSON)>`。
/// 任何非法輸入一律回傳 [PairingAppLinkInvalid] 或 [PairingAppLinkExpired]，絕不拋出未處理例外。
PairingAppLinkResult parsePairingAppLink(String text, {DateTime? now}) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return const PairingAppLinkInvalid('empty');
  if (utf8.encode(trimmed).length > maxPairingAppLinkBytes) return const PairingAppLinkInvalid('too_long');
  if (_controlChars.hasMatch(trimmed)) return const PairingAppLinkInvalid('control_chars');

  final hashIndex = trimmed.indexOf('#');
  if (hashIndex < 0) return const PairingAppLinkInvalid('missing_fragment');
  final prefix = trimmed.substring(0, hashIndex);
  final rawFragment = trimmed.substring(hashIndex + 1);
  if (rawFragment.isEmpty) return const PairingAppLinkInvalid('empty_fragment');

  // 只接受固定前綴 `tapcode://pair`（不接受 https/http、userinfo、port、path 或 query）。
  final uri = Uri.tryParse(prefix);
  if (uri == null ||
      uri.scheme.toLowerCase() != 'tapcode' ||
      uri.host.toLowerCase() != 'pair' ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      uri.hasQuery ||
      uri.path.isNotEmpty) {
    return const PairingAppLinkInvalid('invalid_prefix');
  }

  // Fragment 必須為無填充 base64url。
  if (!_base64UrlNoPad.hasMatch(rawFragment)) {
    return const PairingAppLinkInvalid('invalid_fragment_encoding');
  }

  final List<int> decodedBytes;
  try {
    decodedBytes = base64Url.decode(base64Url.normalize(rawFragment));
  } on FormatException {
    return const PairingAppLinkInvalid('invalid_base64url');
  }
  // 反編回去核對無歧義尾位元（確保正規無填充 base64url）。
  if (base64UrlEncode(decodedBytes).replaceAll('=', '') != rawFragment) {
    return const PairingAppLinkInvalid('non_canonical_base64url');
  }

  final String jsonText;
  try {
    jsonText = utf8.decode(decodedBytes, allowMalformed: false);
  } on FormatException {
    return const PairingAppLinkInvalid('invalid_utf8');
  }

  // 拒絕重複鍵（JSON 物件內任何一層出現重複鍵一律拒絕）。
  if (_hasDuplicateJsonKeys(jsonText)) {
    return const PairingAppLinkInvalid('duplicate_json_key');
  }

  final Object? decoded;
  try {
    decoded = jsonDecode(jsonText);
  } on FormatException {
    return const PairingAppLinkInvalid('invalid_json');
  }
  if (decoded is! Map) return const PairingAppLinkInvalid('json_not_object');
  final map = decoded.cast<String, Object?>();

  final schemaRaw = map['schemaVersion'];
  if (schemaRaw is! int || schemaRaw != pairingAppLinkSchemaVersion) {
    return const PairingAppLinkInvalid('unsupported_schema');
  }

  final backendId = map['backendId'];
  if (backendId is! String || !_backendIdPattern.hasMatch(backendId)) {
    return const PairingAppLinkInvalid('invalid_backend_id');
  }

  final routeRaw = map['route'];
  final route = switch (routeRaw) {
    'nearby' => PairingAppLinkRoute.nearby,
    'tailnet' => PairingAppLinkRoute.tailnet,
    _ => null,
  };
  if (route == null) return const PairingAppLinkInvalid('invalid_route');

  final authorityRaw = map['authority'];
  if (authorityRaw is! String) return const PairingAppLinkInvalid('invalid_authority');
  final parsedAuthority = _parseAuthority(authorityRaw);
  if (parsedAuthority == null) return const PairingAppLinkInvalid('invalid_authority');

  final codeRaw = map['code'];
  if (codeRaw is! String || !_longCode.hasMatch(codeRaw)) {
    return const PairingAppLinkInvalid('invalid_code');
  }

  final spkiRaw = map['spkiSha256'];
  String? spkiSha256;
  if (route == PairingAppLinkRoute.nearby) {
    if (spkiRaw is! String || spkiRaw.isEmpty) {
      return const PairingAppLinkInvalid('missing_spki');
    }
    spkiSha256 = normalizeSpkiSha256Base64Url(spkiRaw, allowPadding: false);
    if (spkiSha256 == null) return const PairingAppLinkInvalid('invalid_spki');
  } else {
    // 第 8.4 節：tailnet 不帶 LAN pin。
    if (spkiRaw != null) return const PairingAppLinkInvalid('unexpected_spki');
  }

  final expiresRaw = map['expiresAt'];
  if (expiresRaw is! int || expiresRaw <= 0 || expiresRaw > _maxExpiresAtMs) {
    return const PairingAppLinkInvalid('invalid_expires_at');
  }
  final DateTime expiresAt;
  try {
    expiresAt = DateTime.fromMillisecondsSinceEpoch(expiresRaw, isUtc: true);
  } on ArgumentError {
    return const PairingAppLinkInvalid('invalid_expires_at');
  }

  final checkNow = (now ?? clock.now()).toUtc();
  if (!expiresAt.isAfter(checkNow)) {
    return PairingAppLinkExpired(expiresAt);
  }

  return PairingAppLinkValid(
    PairingAppLink(
      schemaVersion: pairingAppLinkSchemaVersion,
      backendId: backendId,
      route: route,
      host: parsedAuthority.host,
      port: parsedAuthority.port,
      code: codeRaw,
      expiresAt: expiresAt,
      spkiSha256: spkiSha256,
    ),
  );
}

({String host, int port})? _parseAuthority(String raw) {
  if (raw.isEmpty || raw.contains('/') || raw.contains('?') || raw.contains('#') || raw.contains('@')) return null;
  if (raw.contains(RegExp(r'\s'))) return null;

  String hostPart;
  int port = 443;
  if (raw.startsWith('[')) {
    final close = raw.indexOf(']');
    if (close <= 1) return null;
    hostPart = raw.substring(1, close);
    final rest = raw.substring(close + 1);
    if (rest.isNotEmpty) {
      if (!rest.startsWith(':')) return null;
      final parsedPort = _parsePort(rest.substring(1));
      if (parsedPort == null) return null;
      port = parsedPort;
    }
    try {
      Uri.parseIPv6Address(hostPart);
    } on FormatException {
      return null;
    }
    return (host: hostPart.toLowerCase(), port: port);
  }

  final firstColon = raw.indexOf(':');
  final lastColon = raw.lastIndexOf(':');
  if (firstColon != lastColon) return null;
  if (firstColon >= 0) {
    hostPart = raw.substring(0, firstColon);
    final parsedPort = _parsePort(raw.substring(firstColon + 1));
    if (parsedPort == null) return null;
    port = parsedPort;
  } else {
    hostPart = raw;
  }
  final normalized = _normalizeHost(hostPart);
  if (normalized == null) return null;
  return (host: normalized, port: port);
}

int? _parsePort(String raw) {
  if (raw.isEmpty || !RegExp(r'^[1-9]\d{0,4}$').hasMatch(raw)) return null;
  final value = int.tryParse(raw);
  if (value == null || value < 1 || value > 65535) return null;
  return value;
}

String? _normalizeHost(String raw) {
  final lowered = raw.toLowerCase();
  if (lowered.isEmpty || lowered.length > 253) return null;
  final ipv4 = _ipv4Pattern.firstMatch(lowered);
  if (ipv4 != null) {
    for (var i = 1; i <= 4; i++) {
      final segment = ipv4.group(i)!;
      // 拒絕帶前導零的 IPv4（例如 010.0.0.1），防止被不同解析器解成八進位。
      if (segment.length > 1 && segment.startsWith('0')) return null;
      final octet = int.tryParse(segment);
      if (octet == null || octet < 0 || octet > 255) return null;
    }
    return lowered;
  }
  // 拒絕全數字／簡寫 IPv4 主機名（例如 1.2.3 或 2130706433）。
  if (_allNumericHostPattern.hasMatch(lowered)) return null;
  final trimmedDot = lowered.endsWith('.') ? lowered.substring(0, lowered.length - 1) : lowered;
  if (trimmedDot.isEmpty) return null;
  final labels = trimmedDot.split('.');
  // 拒絕最末段全數字（RFC 1123／WHATWG 主機名規則，避免混淆 IPv4）。
  if (RegExp(r'^\d+$').hasMatch(labels.last)) return null;
  for (final label in labels) {
    if (!_hostLabelPattern.hasMatch(label)) return null;
  }
  return trimmedDot;
}

/// 掃描 JSON 字串，若任一物件層級存在重複鍵回傳 true（避免 `jsonDecode` 靜默後蓋前）。
bool _hasDuplicateJsonKeys(String src) {
  var i = 0;
  final len = src.length;

  void skipWs() {
    while (i < len) {
      final ch = src.codeUnitAt(i);
      if (ch == 0x20 || ch == 0x09 || ch == 0x0a || ch == 0x0d) {
        i++;
      } else {
        break;
      }
    }
  }

  String? readString() {
    if (i >= len || src.codeUnitAt(i) != 0x22 /* " */ ) return null;
    final start = i;
    i++;
    while (i < len) {
      final ch = src.codeUnitAt(i);
      if (ch == 0x5c /* \ */ ) {
        i += 2;
        continue;
      }
      if (ch == 0x22 /* " */ ) {
        i++;
        try {
          return jsonDecode(src.substring(start, i)) as String;
        } on FormatException {
          return null;
        }
      }
      i++;
    }
    return null;
  }

  bool scanValue() {
    skipWs();
    if (i >= len) return false;
    final ch = src.codeUnitAt(i);
    if (ch == 0x7b /* { */ ) {
      i++;
      skipWs();
      final keys = <String>{};
      if (i < len && src.codeUnitAt(i) == 0x7d /* } */ ) {
        i++;
        return false;
      }
      while (i < len) {
        skipWs();
        final key = readString();
        if (key == null) return false;
        if (!keys.add(key)) return true;
        skipWs();
        if (i >= len || src.codeUnitAt(i) != 0x3a /* : */ ) return false;
        i++;
        if (scanValue()) return true;
        skipWs();
        if (i >= len) return false;
        final next = src.codeUnitAt(i);
        if (next == 0x2c /* , */ ) {
          i++;
          continue;
        }
        if (next == 0x7d /* } */ ) {
          i++;
          return false;
        }
        return false;
      }
      return false;
    }
    if (ch == 0x5b /* [ */ ) {
      i++;
      skipWs();
      if (i < len && src.codeUnitAt(i) == 0x5d /* ] */ ) {
        i++;
        return false;
      }
      while (i < len) {
        if (scanValue()) return true;
        skipWs();
        if (i >= len) return false;
        final next = src.codeUnitAt(i);
        if (next == 0x2c /* , */ ) {
          i++;
          continue;
        }
        if (next == 0x5d /* ] */ ) {
          i++;
          return false;
        }
        return false;
      }
      return false;
    }
    if (ch == 0x22 /* " */ ) {
      readString();
      return false;
    }
    // 數字、布林、null：掃到分隔字元為止。
    while (i < len) {
      final c = src.codeUnitAt(i);
      if (c == 0x2c || c == 0x7d || c == 0x5d || c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d) break;
      i++;
    }
    return false;
  }

  return scanValue();
}
