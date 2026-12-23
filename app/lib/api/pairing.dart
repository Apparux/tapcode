// 用配對碼登入。對應網頁端 web/src/pairing.ts（keyFrom、claimPairing、collectPairing、PairingProgress）與
// web/src/PairPhone.tsx：這台裝置產生一把只有自己知道的鑰匙，把它的雜湊交給後端認領配對；已登入的裝置核對數字、允許之後，
// 拿鑰匙領憑據。進行中的配對（鑰匙與領到的憑據）存下來，網路不穩、App 重新打開時接著登入（PairingProgress）。
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;

import '../platform/platform.dart';
import 'api.dart';
import 'transport.dart';

class PairingKey {
  PairingKey._(this.secret, this.verifier, this.check);

  /// 一把新的鑰匙（32 個隨機位元組的十六進位）。
  factory PairingKey.create() {
    final random = Random.secure();
    return PairingKey.from(List.generate(32, (_) => random.nextInt(256)).map(_hex).join());
  }

  /// 鑰匙的雜湊與兩邊畫面上的核對數字（後端照雜湊算的也是這個）。
  factory PairingKey.from(String secret) {
    final digest = sha256.convert(utf8.encode(secret)).bytes;
    final check = (((digest[0] << 8) | digest[1]) % 10000).toString().padLeft(4, '0');
    return PairingKey._(secret, digest.map(_hex).join(), check);
  }

  final String secret;
  final String verifier;
  final String check;

  static String _hex(int byte) => byte.toRadixString(16).padLeft(2, '0');
}

/// 認領之後最多等這麼久（配對 5 分鐘就過期）；網路一直不通時到這裡就停。對應 PairPhone.tsx 的 PAIRING_WINDOW。
const pairingWindow = Duration(minutes: 6);

/// 領到憑據之後，確認它能用（/info）最多再試這麼久。對應 PairPhone.tsx 的 VERIFY_WINDOW。
const verifyWindow = Duration(minutes: 2);

/// 進行中的配對：連哪一台、哪個配對碼、這次的鑰匙與領到的憑據。對應網頁端 pairing.ts 的 PairingProgress（存在分頁的
/// sessionStorage，重新整理後接著用）。App 跟記住的伺服器存在同一個地方（鑰匙圈，見 state/servers.dart 的 ServerStore）：
/// 重新打開 App、按「重试」時接著用同一把鑰匙（再認領一次後端照樣回答）與已經領到的憑據（不再領第二次）。
class PairingProgress {
  const PairingProgress({
    required this.address,
    required this.code,
    required this.secret,
    required this.started,
    this.credential,
    this.routeType,
    this.routeKey,
    this.spkiSha256,
    this.routeHandle,
    this.verifiedName,
    this.expectedBackendId,
  });

  /// 這次配對用一把新的鑰匙。可選附帶被信任的路由、核對過的句柄與 TLS pin，恢復時只沿同一信任邊界。
  factory PairingProgress.start(
    String address,
    String code,
    DateTime now, {
    String? routeType,
    String? routeKey,
    String? spkiSha256,
    String? routeHandle,
    String? verifiedName,
    String? expectedBackendId,
  }) => PairingProgress(
    address: address,
    code: code,
    secret: PairingKey.create().secret,
    started: now,
    routeType: routeType,
    routeKey: routeKey,
    spkiSha256: spkiSha256,
    routeHandle: routeHandle,
    verifiedName: verifiedName,
    expectedBackendId: expectedBackendId,
  );

  /// 存著的那一份；格式不對（舊版、寫壞了）時是 null。
  static PairingProgress? fromJson(Object? json) {
    if (json is! Map) return null;
    final [address, code, secret, started] = [json['address'], json['code'], json['secret'], json['started']];
    if (address is! String || code is! String || secret is! String || started is! int) return null;
    if (address.isEmpty || code.isEmpty || secret.isEmpty) return null;
    final saved = json['credential'];
    final token = saved is Map ? saved['token'] : null;
    final device = saved is Map ? saved['device'] : null;
    if (saved != null && (token is! String || token.isEmpty)) return null;
    final routeType = json['routeType'];
    final routeKey = json['routeKey'];
    final spkiSha256 = json['spkiSha256'];
    final verifiedName = json['verifiedName'];
    final expectedBackendId = json['expectedBackendId'];
    if (routeType != null && (routeType is! String || routeType.isEmpty)) return null;
    if (routeKey != null && (routeKey is! String || routeKey.isEmpty)) return null;
    if (spkiSha256 != null && (spkiSha256 is! String || spkiSha256.isEmpty)) return null;
    if (verifiedName != null && (verifiedName is! String || verifiedName.isEmpty)) return null;
    if (expectedBackendId != null && (expectedBackendId is! String || expectedBackendId.isEmpty)) return null;
    // 約定 2：App 重開後沒有執行期 handle，持久化 JSON 不攜帶亦不恢復 routeHandle。
    return PairingProgress(
      address: address,
      code: code,
      secret: secret,
      started: DateTime.fromMillisecondsSinceEpoch(started),
      credential: token is String ? Credential(token, device is String ? device : '') : null,
      routeType: routeType as String?,
      routeKey: routeKey as String?,
      spkiSha256: spkiSha256 as String?,
      verifiedName: verifiedName as String?,
      expectedBackendId: expectedBackendId as String?,
    );
  }

  /// 整理過的網址（address.dart 的 normalizeAddress）。
  final String address;

  /// 配對碼：輸入的短碼（cleanCode 過的）或掃到的 32 位長碼。
  final String code;

  /// 只有這台裝置知道的鑰匙；交給後端的雜湊與核對數字照它算（[key]）。
  final String secret;

  /// 做這把鑰匙的時刻。
  final DateTime started;

  /// 領到的憑據；還沒領到是 null。
  final Credential? credential;

  /// 被信任的連線路徑類型（manual / tailnet / nearby）；舊版手動配對為 null。
  final String? routeType;

  /// 被信任的路徑識別鍵（例如 `nearby:<serviceId>` 或 `tailnet:<networkId>:<peerStableId>`）。
  final String? routeKey;

  /// 附近 TLS 釘選的 SPKI SHA-256（base64url）；僅釘選路徑使用，恢復時不可跨 pin 沿用。
  final String? spkiSha256;

  /// 原生橋接核對並簽發的不透明路徑句柄；恢復非手動配對進度時必須沿用同一句柄，不得退回未釘選直連。
  final String? routeHandle;

  /// 經正式釘選握手核對過的服務名稱（恢復配對進度寫回 [NearbyServerRoute] 使用）。
  final String? verifiedName;

  /// 由可信 QR 指定的預期 backendId（恢復配對進度仍必須核對）。
  final String? expectedBackendId;

  /// 是否綁定於非手動路徑、核對句柄或 TLS pin（不得退回未釘選的手動直連）。
  bool get hasRestrictedRoute =>
      (routeType != null && routeType != 'manual') || routeKey != null || spkiSha256 != null || routeHandle != null;

  /// 轉換為 [TransportRoute]：
  /// - 舊手動配對回傳 [TransportRoute.manual]；
  /// - 附近／tailnet 配對唯有具備完整核對資訊（含非空 [routeHandle]）才回傳對應 [BridgeRoute]，否則回 null 禁止恢復。
  TransportRoute? get transportRoute {
    if (!hasRestrictedRoute) return TransportRoute.manual;
    final handle = routeHandle;
    if (handle == null || handle.isEmpty) return null;
    return switch (routeType) {
      'nearby'
          when spkiSha256 != null &&
              spkiSha256!.isNotEmpty &&
              routeKey != null &&
              routeKey!.startsWith('nearby:') &&
              routeKey!.length > 'nearby:'.length =>
        BridgeRoute(kind: BridgeRouteKind.nearby, handle: handle, origin: address),
      'tailnet' when routeKey != null && routeKey!.startsWith('tailnet:') && routeKey!.length > 'tailnet:'.length =>
        BridgeRoute(kind: BridgeRouteKind.tailnet, handle: handle, origin: address),
      _ => null,
    };
  }

  PairingKey get key => PairingKey.from(secret);

  /// 是不是這一台、這個配對碼與同一信任邊界（含路徑句柄）的那一次。
  bool matches(
    String address,
    String code, {
    String? routeType,
    String? routeKey,
    String? spkiSha256,
    String? routeHandle,
  }) =>
      this.address == address &&
      this.code == code &&
      this.routeType == routeType &&
      this.routeKey == routeKey &&
      this.spkiSha256 == spkiSha256 &&
      this.routeHandle == routeHandle;

  /// 還能不能接著做：領到了憑據的一直可以（確認之前都留著；失效了的，後端確認時會說）。只有鑰匙的過了認領後等待的期限
  /// （[pairingWindow]），配對早已過期，不再接著用。
  bool resumableAt(DateTime now) => credential != null || now.difference(started) < pairingWindow;

  /// 領到了憑據的這一份（保留原路由、句柄與 pin 信任邊界）。
  PairingProgress collected(Credential credential) => PairingProgress(
    address: address,
    code: code,
    secret: secret,
    started: started,
    credential: credential,
    routeType: routeType,
    routeKey: routeKey,
    spkiSha256: spkiSha256,
    routeHandle: routeHandle,
    verifiedName: verifiedName,
    expectedBackendId: expectedBackendId,
  );

  Map<String, Object?> toJson() => {
    'address': address,
    'code': code,
    'secret': secret,
    'started': started.millisecondsSinceEpoch,
    if (credential case final got?) 'credential': {'token': got.token, 'device': got.device},
    'routeType': ?routeType,
    'routeKey': ?routeKey,
    'spkiSha256': ?spkiSha256,
    'verifiedName': ?verifiedName,
    'expectedBackendId': ?expectedBackendId,
  };
}

/// 輸入的配對碼：去掉空白與連字號、轉大寫（8 位的短碼）。掃碼得到的 32 位長碼照原樣。
String cleanCode(String input) {
  final text = input.replaceAll(RegExp(r'[\s-]'), '');
  return text.length == 8 ? text.toUpperCase() : text;
}

/// 認領之後拿到的：是誰開的配對（顯示「在「…」上确认这台设备」）。
class Claimed {
  Claimed(this.by);

  final String by;
}

/// 領到的憑據。
class Credential {
  Credential(this.token, this.device);

  final String token;
  final String device;
}

Future<Claimed> claimPairing(Api api, String code, String name, String verifier) async {
  final json = await api.post<Map<String, dynamic>>('/pair/claim', {'code': code, 'name': name, 'verifier': verifier});
  return Claimed(json['by'] as String? ?? '');
}

/// 還在等是 null；被拒絕、過期時後端回錯誤。
Future<Credential?> collectPairing(Api api, String code, String secret) async {
  final json = await api.post<Map<String, dynamic>>('/pair/collect', {'code': code, 'secret': secret});
  if (json['state'] != 'approved') return null;
  return Credential(json['token'] as String, json['device'] as String? ?? '');
}

/// 頁面自己說是什麼（會話串流登入時的 `client`；狀態列「设备」那一層寫在裝置後面，裝置那一段由看的那一頁照 User-Agent
/// 認）。對應網頁端 devices.ts 的 clientLabel（Tap-Code.app 寫「Tap-Code 应用」、瀏覽器寫瀏覽器的名稱）：原生版是
/// 「Tap-Code 应用」；Flutter 網頁版寫「Tap-Code 网页应用」，以便在「设备与登录」清單中區分原生與網頁端。
String clientLabelFor({required bool web}) => web ? 'Tap-Code 网页应用' : 'Tap-Code 应用';

/// 這個平台的 [clientLabelFor]。
String get clientLabel => clientLabelFor(web: isWebApp);

/// 這台裝置在後端「设备与登录」裡的名稱。對應網頁端 devices.ts 的 defaultDeviceName（「iPhone · Safari」這類）。
String deviceName({required bool phone, TargetPlatform? platform}) {
  if (browserDevice != null) return '$browserDevice · ${clientLabelFor(web: true)}';
  final kind = switch (platform ?? defaultTargetPlatform) {
    TargetPlatform.windows => 'Windows',
    TargetPlatform.android => 'Android',
    _ => phone ? 'iPhone' : 'Mac',
  };
  return '$kind · ${clientLabelFor(web: false)}';
}

/// 用訪問憑據換成這台裝置自己的憑據（之後可以單獨登出）；後端不支援或失敗時是 null。對應 devices.ts 的 registerDevice。
Future<Credential?> registerDevice(Api api, String name) async {
  try {
    final json = await api.post<Map<String, dynamic>>('/devices', {'name': name});
    return Credential(json['secret'] as String, json['id'] as String? ?? '');
  } on ApiError {
    return null;
  }
}
