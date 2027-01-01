// 記住的伺服器與這台裝置在那台的憑據。對應網頁端記在瀏覽器的登入資訊（web/src/connection.ts 的 storedCredential）
// 與「服务器」清單（web/src/servers.ts）；App 存在系統的鑰匙圈（flutter_secure_storage），不存成一般檔案。macOS 的臨時
// 簽名版用不了鑰匙圈，改存在 App 自己的資料夾（見 KeychainStore）。登入頁進行中的配對（鑰匙與領到還沒確認可用的憑據，
// api/pairing.dart 的 PairingProgress）也存在同一個地方。
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../api/pairing.dart' show PairingProgress;
import '../api/transport.dart';
import '../logic/nearby_fingerprint.dart' show normalizeSpkiSha256Base64Url;
import '../platform/platform.dart';

/// 設定的「服务器」裡有沒有「直接连接」（這台裝置自己連第二台，憑據存在這台裝置）。原生版才有：網頁版的頁面是
/// 某一台後端給的，瀏覽器不讓它連別的來源（那台要另外把這個網站列進 `TAP_CODE_ORIGINS` 才行），所以不提供；
/// 驗收時用 `--dart-define=TAP_CODE_DIRECT_WEB=true` 建網頁版打開它。
const directConnect = !isWebApp || bool.fromEnvironment('TAP_CODE_DIRECT_WEB');

/// 伺服器的連線路徑類型。
enum ServerRouteKind { manual, tailnet, nearby }

/// 連到同一台伺服器（同一個 backendId）的單條已驗證路徑。
/// 一台伺服器可同時記住手動網址、tailnet 與附近三種路徑，不建立多台同名伺服器。
@immutable
sealed class ServerRoute {
  const ServerRoute();

  ServerRouteKind get kind;

  /// 同一台伺服器內部的路徑穩定識別鍵，供合併與切換使用。
  String get key;

  Map<String, Object?> toJson();

  /// 解析 JSON 路徑項目；未知或格式毀損的項目回傳 null 並靜默忽略，保持向前相容。
  static ServerRoute? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final json = raw.cast<String, dynamic>();
    return switch (json['type']) {
      'manual' => ManualServerRoute.fromJson(json),
      'tailnet' => TailnetServerRoute.fromJson(json),
      'nearby' => NearbyServerRoute.fromJson(json),
      _ => null,
    };
  }
}

/// 手動網址路徑：沿用原 [Server.address]。
@immutable
final class ManualServerRoute extends ServerRoute {
  const ManualServerRoute({required this.address});

  static ManualServerRoute? fromJson(Map<String, dynamic> json) {
    final address = json['address'];
    if (address is! String || address.isEmpty) return null;
    return ManualServerRoute(address: address);
  }

  final String address;

  @override
  ServerRouteKind get kind => ServerRouteKind.manual;

  @override
  String get key => 'manual';

  @override
  Map<String, Object?> toJson() => {'type': 'manual', 'address': address};

  @override
  bool operator ==(Object other) => other is ManualServerRoute && other.address == address;

  @override
  int get hashCode => Object.hash(kind, address);
}

/// 內建 tailnet 路徑：以 network/profile ID 與穩定 peerStableId 綁定 HTTPS 名稱與端口。
@immutable
final class TailnetServerRoute extends ServerRoute {
  const TailnetServerRoute({
    required this.networkId,
    required this.peerStableId,
    required this.host,
    this.port = 443,
    this.routeHandle,
  });

  static TailnetServerRoute? fromJson(Map<String, dynamic> json) {
    final networkId = json['networkId'];
    final peerStableId = json['peerStableId'];
    final host = json['host'];
    final rawPort = json['port'];
    if (networkId is! String || networkId.isEmpty) return null;
    if (peerStableId is! String || peerStableId.isEmpty) return null;
    if (host is! String || host.isEmpty) return null;
    final port = rawPort == null ? 443 : (rawPort is int ? rawPort : null);
    if (port == null || port < 1 || port > 65535) return null;
    // 約定 2：App 重開後沒有執行期 handle，持久化 JSON 不讀回 routeHandle。
    return TailnetServerRoute(networkId: networkId, peerStableId: peerStableId, host: host, port: port);
  }

  /// Tailnet 的網路或設定檔識別（防止跨 tailnet 混用）。
  final String networkId;

  /// Tailscale 節點穩定識別（StableNodeID），改名時依此更新。
  final String peerStableId;

  /// 經過驗證的 tailnet HTTPS 主機名（MagicDNS 名稱，不以 tail IP 作憑證名）。
  final String host;

  /// HTTPS 端口，預設 443。
  final int port;

  /// 原生橋接核對後簽發的不透明路徑句柄；交給 `transportFor` 走原生橋接。
  final String? routeHandle;

  String get authority => port == 443 ? host : '$host:$port';
  String get baseUrl => 'https://$authority';

  @override
  ServerRouteKind get kind => ServerRouteKind.tailnet;

  @override
  String get key => 'tailnet:$networkId:$peerStableId';

  TailnetServerRoute copyWith({String? host, int? port, String? routeHandle, bool clearRouteHandle = false}) {
    final nextHost = host ?? this.host;
    final nextPort = port ?? this.port;
    final endpointChanged = nextHost != this.host || nextPort != this.port;
    final nextHandle = clearRouteHandle ? null : routeHandle ?? (endpointChanged ? null : this.routeHandle);
    return TailnetServerRoute(
      networkId: networkId,
      peerStableId: peerStableId,
      host: nextHost,
      port: nextPort,
      routeHandle: nextHandle,
    );
  }

  @override
  Map<String, Object?> toJson() => {
    'type': 'tailnet',
    'networkId': networkId,
    'peerStableId': peerStableId,
    'host': host,
    'port': port,
  };

  @override
  bool operator ==(Object other) =>
      other is TailnetServerRoute &&
      other.networkId == networkId &&
      other.peerStableId == peerStableId &&
      other.host == host &&
      other.port == port &&
      other.routeHandle == routeHandle;

  @override
  int get hashCode => Object.hash(kind, networkId, peerStableId, host, port, routeHandle);
}

bool _isValidHttpsOrigin(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null || uri.scheme != 'https' || uri.host.isEmpty || uri.hasQuery || uri.hasFragment) return false;
  return uri.path.isEmpty || uri.path == '/';
}

/// 局域網「附近」路徑：綁定服務識別、已驗證實例名、SPKI SHA-256 指紋釘選與原生橋接核對句柄。
@immutable
final class NearbyServerRoute extends ServerRoute {
  const NearbyServerRoute({
    required this.serviceId,
    required this.verifiedName,
    required this.spkiSha256,
    this.lastAddress,
    this.routeHandle,
  });

  static NearbyServerRoute? fromJson(Map<String, dynamic> json) {
    final serviceId = json['serviceId'];
    final verifiedName = json['verifiedName'];
    final spkiSha256 = json['spkiSha256'];
    final lastAddress = json['lastAddress'] ?? json['origin'];
    if (serviceId is! String || serviceId.isEmpty) return null;
    if (verifiedName is! String || verifiedName.isEmpty) return null;
    if (spkiSha256 is! String || spkiSha256.isEmpty) return null;
    final normalizedPin = normalizeSpkiSha256Base64Url(spkiSha256);
    if (normalizedPin == null) return null;
    if (lastAddress != null) {
      if (lastAddress is! String || lastAddress.isEmpty || !_isValidHttpsOrigin(lastAddress)) return null;
    }
    // 約定 2：App 重開後沒有執行期 handle，持久化 JSON 不讀回 routeHandle。
    return NearbyServerRoute(
      serviceId: serviceId,
      verifiedName: verifiedName,
      spkiSha256: normalizedPin,
      lastAddress: lastAddress as String?,
    );
  }

  /// Bonjour 服務識別。
  final String serviceId;

  /// 已通過釘選驗證的實例／服務名稱。
  final String verifiedName;

  /// 葉憑證 DER SubjectPublicKeyInfo 的 SHA-256（base64url）。
  final String spkiSha256;

  /// 最近一次通過釘選核對的 HTTPS 位址（僅供原生橋接綁定 origin，絕不直接撥號或寫入 [Server.address]）。
  final String? lastAddress;

  /// 原生橋接核對指紋後簽發的不透明路徑句柄；局域網連線一律透過此句柄走 `transportFor`，絕不退回直連。
  final String? routeHandle;

  @override
  ServerRouteKind get kind => ServerRouteKind.nearby;

  @override
  String get key => 'nearby:$serviceId';

  NearbyServerRoute copyWith({
    String? verifiedName,
    String? lastAddress,
    bool clearLastAddress = false,
    String? routeHandle,
    bool clearRouteHandle = false,
  }) {
    final nextAddress = clearLastAddress ? null : lastAddress ?? this.lastAddress;
    final addressChanged = nextAddress != this.lastAddress;
    // 候選位址改變時不得默默沿用舊句柄，必須由新一輪核對提供新句柄。
    final nextHandle = clearRouteHandle ? null : routeHandle ?? (addressChanged ? null : this.routeHandle);
    return NearbyServerRoute(
      serviceId: serviceId,
      verifiedName: verifiedName ?? this.verifiedName,
      spkiSha256: spkiSha256,
      lastAddress: nextAddress,
      routeHandle: nextHandle,
    );
  }

  @override
  Map<String, Object?> toJson() => {
    'type': 'nearby',
    'serviceId': serviceId,
    'verifiedName': verifiedName,
    'spkiSha256': spkiSha256,
    'lastAddress': ?lastAddress,
  };

  @override
  bool operator ==(Object other) =>
      other is NearbyServerRoute &&
      other.serviceId == serviceId &&
      other.verifiedName == verifiedName &&
      other.spkiSha256 == spkiSha256 &&
      other.lastAddress == lastAddress &&
      other.routeHandle == routeHandle;

  @override
  int get hashCode => Object.hash(kind, serviceId, verifiedName, spkiSha256, lastAddress, routeHandle);
}

/// 將 [ServerRoute] 轉為連線層使用的 [TransportRoute]：
/// - 手動網址轉為 [TransportRoute.manual]；
/// - 附近／tailnet 路徑唯有攜帶原生橋接核對過的非空 `routeHandle` 才轉為 [BridgeRoute]，否則回傳 null（絕不退回直連）。
TransportRoute? transportRouteOf(ServerRoute route) => switch (route) {
  ManualServerRoute() => TransportRoute.manual,
  NearbyServerRoute(:final routeHandle, :final lastAddress) =>
    routeHandle != null && routeHandle.isNotEmpty && lastAddress != null && lastAddress.isNotEmpty
        ? BridgeRoute(kind: BridgeRouteKind.nearby, handle: routeHandle, origin: lastAddress)
        : null,
  TailnetServerRoute(:final routeHandle, :final baseUrl) =>
    routeHandle != null && routeHandle.isNotEmpty
        ? BridgeRoute(kind: BridgeRouteKind.tailnet, handle: routeHandle, origin: baseUrl)
        : null,
};

/// 為既有伺服器首次綁定或變更非手動路徑時必備的授權證明：
/// 不能僅憑匿名 backendId 相同便附加新路徑或換 pin 沿用舊憑據。
@immutable
sealed class RouteBindingProof {
  const RouteBindingProof();
}

/// 經由可信裝置顯示之版本化 QR 完成核對與配對。
final class TrustedQrRouteProof extends RouteBindingProof {
  const TrustedQrRouteProof({required this.code, required this.expectedBackendId});

  final String code;
  final String expectedBackendId;
}

/// 經由人工完整逐組核對 8 組指紋並通過正式釘選握手後的新配對。
final class ManualVerifyRouteProof extends RouteBindingProof {
  const ManualVerifyRouteProof({required this.probeId, required this.spkiSha256});

  final String probeId;
  final String spkiSha256;
}

/// 經由既已配對的可信通道授權綁定（例如同 tailnet 改名後已通過 TLS 驗證與通道授權）。
final class AuthenticatedChannelRouteProof extends RouteBindingProof {
  const AuthenticatedChannelRouteProof({required this.authorizedDevice, required this.verifiedToken});

  final String authorizedDevice;
  final String verifiedToken;
}

List<ServerRoute> _parseRoutes(Object? raw) {
  if (raw is! List) return const [];
  final out = <ServerRoute>[];
  final seen = <String>{};
  for (final item in raw) {
    final route = ServerRoute.fromJson(item);
    if (route == null || !seen.add(route.key)) continue;
    out.add(route);
  }
  return List.unmodifiable(out);
}

List<ServerRoute> _mergeRoutes(List<ServerRoute> existing, List<ServerRoute> incoming) {
  if (incoming.isEmpty) return List.unmodifiable(existing);
  final out = [...existing];
  for (final route in incoming) {
    final index = out.indexWhere((item) => item.key == route.key);
    if (index >= 0) {
      out[index] = route;
    } else {
      out.add(route);
    }
  }
  return List.unmodifiable(out);
}

/// 一台記住的伺服器。原生 App 只連目前選擇的一台，其餘只保留登入憑據。
@immutable
class Server {
  const Server({
    required this.id,
    required this.name,
    required this.address,
    required this.token,
    this.device = '',
    this.icon,
    this.off = false,
    this.selected = false,
    this.routes = const [],
    this.activeRouteKey,
  });

  factory Server.fromJson(Map<String, dynamic> json) => Server(
    id: json['id'] as String,
    name: json['name'] as String? ?? '',
    address: json['address'] as String,
    token: json['token'] as String,
    device: json['device'] as String? ?? '',
    icon: json['icon'] as String?,
    off: json['off'] == true,
    selected: json['selected'] == true,
    routes: _parseRoutes(json['routes']),
    activeRouteKey: json['activeRoute'] is String && (json['activeRoute'] as String).isNotEmpty
        ? json['activeRoute'] as String
        : null,
  );

  /// 後端的 backendId。
  final String id;
  final String name;
  final String address;

  /// 這台裝置的憑據（記住此設備時是後端發的裝置憑據，不是使用者貼上的 token）。
  final String token;

  /// 裝置憑據的 ID（「设备与登录」裡的那一列）；用 token 直接登入時是空的。
  final String device;

  /// 在這台裝置上給它選的圖示（設定的「服务器」裡直接連接的那台的一頁）；沒選時照那台自己的，再沒有照系統。
  final String? icon;

  /// 舊版直接連線的斷開記號，保留讀寫相容；目前是否連線由 selected 決定。
  final bool off;

  /// 這台裝置目前選擇的根伺服器；舊資料沒有時使用首台。
  final bool selected;

  /// 已驗證的連線路徑清單（可選）；舊資料未保存此欄位時為空，[effectiveRoutes] 仍會回傳原手動網址。
  final List<ServerRoute> routes;

  /// 使用者目前偏好的已驗證路徑鍵；未指定時沿用原手動位址或首條可用路徑。
  final String? activeRouteKey;

  /// 實際可用的已驗證路徑：舊資料尚未顯式寫入 [routes] 時，自動映射原 [address] 為手動路徑。
  List<ServerRoute> get effectiveRoutes {
    if (routes.isNotEmpty) return routes;
    if (address.isEmpty) return const [];
    return [ManualServerRoute(address: address)];
  }

  /// 依路徑鍵查找已驗證路徑。
  ServerRoute? routeByKey(String key) => effectiveRoutes.where((route) => route.key == key).firstOrNull;

  ManualServerRoute? get manualRoute => effectiveRoutes.whereType<ManualServerRoute>().firstOrNull;

  TailnetServerRoute? get tailnetRoute => effectiveRoutes.whereType<TailnetServerRoute>().firstOrNull;

  NearbyServerRoute? get nearbyRoute => effectiveRoutes.whereType<NearbyServerRoute>().firstOrNull;

  /// 驗證對既有紀錄合併單條非手動路徑時是否符合第 5 節授權約束（供 [mergeRoute] 與 [Servers.add] 共用）。
  static void _verifyNonManualBinding({
    required String serverId,
    required String currentToken,
    required List<ServerRoute> existingRoutes,
    required ServerRoute incoming,
    required RouteBindingProof proof,
    required String? newToken,
  }) {
    if (proof is TrustedQrRouteProof && proof.expectedBackendId != serverId) {
      throw StateError('二維碼預期的伺服器識別與目前紀錄不符');
    }
    if (proof is AuthenticatedChannelRouteProof) {
      if (proof.verifiedToken.isEmpty || proof.verifiedToken != currentToken) {
        throw StateError('已配對通道授權憑據與目前紀錄不符');
      }
    }
    final hasNewToken = newToken != null && newToken.isNotEmpty && newToken != currentToken;
    final existing = existingRoutes.where((item) => item.key == incoming.key).firstOrNull;

    if (incoming is NearbyServerRoute) {
      final normalizedPin = normalizeSpkiSha256Base64Url(incoming.spkiSha256);
      if (normalizedPin == null) {
        throw ArgumentError.value(incoming.spkiSha256, 'route.spkiSha256', '無效的附近指紋');
      }
      if (proof is ManualVerifyRouteProof && normalizeSpkiSha256Base64Url(proof.spkiSha256) != normalizedPin) {
        throw StateError('人工核對證明與目標路徑指紋不一致');
      }
      if (existing is NearbyServerRoute) {
        final pinChanged = existing.spkiSha256 != normalizedPin;
        final addressChanged = existing.lastAddress != incoming.lastAddress;
        if (pinChanged && !hasNewToken) {
          throw StateError('附近路徑指紋已變更，必須完成新配對並替換憑據');
        }
        if ((pinChanged || addressChanged) &&
            existing.routeHandle != null &&
            existing.routeHandle!.isNotEmpty &&
            incoming.routeHandle == existing.routeHandle) {
          throw StateError('附近路徑指紋或位址已變更，不能沿用舊的連線句柄');
        }
      }
      // 除已認證通道授權外，綁定新附近路徑或以 QR／人工證明更新時一律要求新憑據，不得沿用舊 token。
      if (proof is! AuthenticatedChannelRouteProof && !hasNewToken) {
        throw StateError('綁定附近路徑必須完成新配對並提供新憑據');
      }
      return;
    }

    if (incoming is TailnetServerRoute) {
      if (proof is ManualVerifyRouteProof) {
        throw StateError('人工指紋證明不適用於 tailnet 路徑');
      }
      if (proof is! AuthenticatedChannelRouteProof && !hasNewToken) {
        throw StateError('綁定 tailnet 路徑必須完成新配對並提供新憑據');
      }
    }
  }

  /// 合併一條已通過授權驗證的路徑至本伺服器紀錄（同 key 覆寫更新，不重複建立，絕不覆寫既有手動網址 [address]）。
  /// 依第 5 節規定：
  /// - 非手動路徑首次加入或更新須提供 [proof]；
  /// - [TrustedQrRouteProof.expectedBackendId] 必須與 [id] 一致；
  /// - 除 [AuthenticatedChannelRouteProof] 外，綁定非手動路徑一律須提供不同於舊憑據的 [newToken]；
  /// - 若既有附近路徑的 [NearbyServerRoute.spkiSha256] 變更（換金鑰），必須同時提供新憑據與新句柄。
  Server mergeRoute(
    ServerRoute route, {
    required RouteBindingProof proof,
    String? newToken,
    String? newDevice,
    bool select = false,
  }) {
    if (route is! ManualServerRoute) {
      _verifyNonManualBinding(
        serverId: id,
        currentToken: token,
        existingRoutes: effectiveRoutes,
        incoming: route,
        proof: proof,
        newToken: newToken,
      );
    } else if (proof is AuthenticatedChannelRouteProof) {
      if (proof.verifiedToken.isEmpty || proof.verifiedToken != token) {
        throw StateError('已配對通道授權憑據與目前紀錄不符');
      }
    } else if (proof is TrustedQrRouteProof && proof.expectedBackendId != id) {
      throw StateError('二維碼預期的伺服器識別與目前紀錄不符');
    }

    // 保留原手動網址：僅當原紀錄有手動 address 且尚未寫入 routes 時，將原 address 實體化為 ManualServerRoute。
    final base = routes.isNotEmpty
        ? routes
        : (address.isNotEmpty ? [ManualServerRoute(address: address)] : const <ServerRoute>[]);
    final merged = _mergeRoutes(base, [route]);
    final nextAddress = route is ManualServerRoute ? route.address : address;
    return copyWith(
      address: nextAddress,
      token: newToken ?? token,
      device: newDevice ?? device,
      routes: merged,
      activeRouteKey: select ? route.key : activeRouteKey,
    );
  }

  /// 移除指定鍵的路徑；若移除的是目前偏好路徑，一併清除偏好鍵；若舊資料無 [routes] 而移除 `'manual'` 則清空 [address]。
  Server removeRoute(String key) {
    if (routes.isEmpty && key == 'manual') {
      return copyWith(address: '', clearActiveRouteKey: true);
    }
    final next = [
      for (final route in routes)
        if (route.key != key) route,
    ];
    return copyWith(address: key == 'manual' ? '' : address, routes: next, clearActiveRouteKey: activeRouteKey == key);
  }

  /// App 重開後存下的附近／tailnet 路徑缺少執行期句柄時的狀態文案。
  static const reverifyMessage = '需要重新验证';

  /// 目前啟用的已驗證路徑：若有指定 [activeRouteKey] 則取對應路徑；否則優先原手動路徑，再取首條可用路徑。
  ServerRoute? get activeRoute {
    final key = activeRouteKey;
    if (key != null && key.isNotEmpty) return routeByKey(key);
    return manualRoute ?? effectiveRoutes.firstOrNull;
  }

  /// 目前啟用路徑的「網址＋傳輸路徑」單一入口：
  /// - 手動路徑回傳原 [address] 與 [TransportRoute.manual]；
  /// - 附近／tailnet 路徑回傳已核對的 origin 與對應 [BridgeRoute]（App 重開後無句柄時 `route` 為 null）。
  ({String address, TransportRoute? route}) get activeEndpoint {
    final route = activeRoute;
    return switch (route) {
      ManualServerRoute(:final address) => (address: address, route: TransportRoute.manual),
      NearbyServerRoute(:final lastAddress) => (address: lastAddress ?? '', route: transportRouteOf(route)),
      TailnetServerRoute(:final baseUrl) => (address: baseUrl, route: transportRouteOf(route)),
      null => (address: address, route: address.isNotEmpty ? TransportRoute.manual : null),
    };
  }

  /// 實際供連線層建立請求與綁定 origin 使用的位址；絕不寫入 [Server.address]。
  String get connectAddress => activeEndpoint.address;

  /// 介面顯示用位址（有手動網址優先顯示手動網址，否則顯示目前路徑的 origin）。
  String get displayAddress => address.isNotEmpty ? address : connectAddress;

  /// 目前啟用路徑對應的 [TransportRoute]；非手動路徑缺少執行期句柄時為 null（絕不退回直連）。
  TransportRoute? get transportRoute => activeEndpoint.route;

  /// 目前是否透過橋接路徑（附近或 tailnet）連線。
  bool get usesBridgedRoute => activeRoute is NearbyServerRoute || activeRoute is TailnetServerRoute;

  /// App 重開後存下的附近／tailnet 路徑缺少執行期句柄，須顯示「需要重新验证」且不自動連線。
  bool get needsReverify => usesBridgedRoute && transportRoute == null;

  /// 連到這台的連線層（api/transport.dart）：工作區、登入、更新頁與通知都經這裡取得。
  /// - 手動路徑走預設實作；
  /// - 附近／tailnet 路徑具備執行期核對句柄時走 `transportFor`；
  /// - 缺少句柄（App 重開後）回傳每個操作皆失敗的連線層，顯示「需要重新验证」，絕不退回直連。
  ServerTransport get transport {
    final endpoint = activeEndpoint;
    if (needsReverify) {
      return BlockedTransport(() => TransportError(reverifyMessage, null, 'reverify_required'));
    }
    final route = endpoint.route;
    if (route == null || endpoint.address.isEmpty) {
      return BlockedTransport(() => TransportError('尚未配置可用的连接路径', null, 'route_unavailable'));
    }
    return transportFor(endpoint.address, route);
  }

  /// 換掉幾個欄位。`icon` 要清掉時給 `clearIcon`；`activeRouteKey` 要清掉時給 `clearActiveRouteKey`。
  Server copyWith({
    String? name,
    String? address,
    String? token,
    String? device,
    String? icon,
    bool clearIcon = false,
    bool? off,
    bool? selected,
    List<ServerRoute>? routes,
    String? activeRouteKey,
    bool clearActiveRouteKey = false,
  }) => Server(
    id: id,
    name: name ?? this.name,
    address: address ?? this.address,
    token: token ?? this.token,
    device: device ?? this.device,
    icon: clearIcon ? null : icon ?? this.icon,
    off: off ?? this.off,
    selected: selected ?? this.selected,
    routes: routes != null ? List.unmodifiable(routes) : this.routes,
    activeRouteKey: clearActiveRouteKey ? null : activeRouteKey ?? this.activeRouteKey,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'address': address,
    'token': token,
    'device': device,
    'icon': ?icon,
    if (off) 'off': true,
    if (selected) 'selected': true,
    if (routes.isNotEmpty) 'routes': [for (final route in routes) route.toJson()],
    'activeRoute': ?activeRouteKey,
  };
}

/// 存放的地方：正式是鑰匙圈，測試換成記憶體裡的。
abstract class ServerStore {
  Future<List<Server>> load();
  Future<void> save(List<Server> servers);

  /// 進行中的配對（鑰匙與領到還沒確認可用的憑據）：跟記住的伺服器存在同一個地方；沒有是 null。
  Future<PairingProgress?> loadPairing();

  /// 存下進行中的配對；null 是清掉。
  Future<void> savePairing(PairingProgress? progress);

  /// 讀取原生用戶端本機開發環境的 GitHub 訪問權杖（儲存於系統鑰匙圈，不進 Prefs JSON）。
  Future<String?> loadClientDevToken();

  /// 儲存或清除原生用戶端本機開發環境的 GitHub 訪問權杖；null 或空字串代表刪除。
  Future<void> saveClientDevToken(String? token);

  /// 讀取 iOS 開發版自建簽名服務的客戶端訪問權杖（儲存於系統鑰匙圈，不進 Prefs JSON）。
  Future<String?> loadIosSignerToken();

  /// 儲存或清除 iOS 開發版自建簽名服務的客戶端訪問權杖；null 或空字串代表刪除。
  Future<void> saveIosSignerToken(String? token);

  /// 系統鑰匙圈用不了，憑據改存在 App 資料夾裡、未加密的檔案（見 [KeychainStore]）：設定頁照它說明權杖存在哪裡。
  bool get inFile;
}

/// 鑰匙圈缺少權限（errSecMissingEntitlement，-34018）：macOS 上 App 沒有用開發者帳號的描述檔簽名時（發佈的是臨時簽名，
/// 見 app/build-macos.sh），系統不讓它用資料保護鑰匙圈（flutter_secure_storage 在 macOS 預設用它），
/// 讀、寫、刪都會回這個錯。
bool missingEntitlement(Object error) => error is PlatformException && error.details == -34018;

List<Server> _decode(String? text) {
  if (text == null || text.isEmpty) return [];
  try {
    return [for (final item in jsonDecode(text) as List) Server.fromJson((item as Map).cast<String, dynamic>())];
  } on FormatException {
    return [];
  }
}

String _encode(List<Server> servers) => jsonEncode([for (final server in servers) server.toJson()]);

PairingProgress? _decodePairing(String? text) {
  if (text == null || text.isEmpty) return null;
  try {
    return PairingProgress.fromJson(jsonDecode(text));
  } on FormatException {
    return null;
  }
}

/// 存在本機檔案裡的檔名：網頁版（[BrowserStore]）與鑰匙圈用不了時（[KeychainStore]）共用。
const _serversFile = 'servers';
const _pairingFile = 'pairing';
const _clientDevTokenFile = 'client-dev-token';
const _iosSignerTokenFile = 'ios-signer-token';

class KeychainStore implements ServerStore {
  KeychainStore({
    this._storage = const FlutterSecureStorage(aOptions: AndroidOptions(resetOnError: false)),
    Future<LocalFile> Function(String name)? open,
  }) : _open = open ?? openPrivateLocal;

  static const _key = 'tap-code.servers';
  static const _pairingKey = 'tap-code.pairing';
  static const _clientDevTokenKey = 'tap-code.client-dev-token';
  static const _iosSignerTokenKey = 'tap-code.ios-signer-token';
  final FlutterSecureStorage _storage;
  final Future<LocalFile> Function(String name) _open;

  @visibleForTesting
  FlutterSecureStorage get storage => _storage;

  /// 鑰匙圈用不了（[missingEntitlement]）：改存在 App 自己的資料夾，跟網頁版存在 localStorage 同一個做法。macOS 的 App
  /// 資料夾由平台提供（macOS 是 ~/Library/Application Support/com.tap-code.client）；檔案未加密，權限設為只有目前的
  /// 系統使用者讀得到（0600，見 openPrivateLocal）。`macos/` 的 Tap-Code.app 則在 WebKit 的 localStorage 保存登入。
  /// 之後用自己的憑證與描述檔重新簽名、鑰匙圈能用了，下次打開時搬回鑰匙圈（[load]）。
  bool _inFile = false;

  /// 現在存在檔案裡（鑰匙圈用不了）。
  @override
  bool get inFile => _inFile;

  /// iOS 的鑰匙圈在 App 刪掉之後還留著：重新安裝的第一次打開時清掉（記住的伺服器與進行中的配對），跟使用者想的一樣（刪了
  /// App 就登出）。記號放在 App 自己的資料夾裡（刪掉 App 時一起刪）。不用環境變數 HOME，避免在部分執行環境指向非 App 資料夾。
  Future<void> _forgetAfterReinstall() async {
    final marker = await _open('tap-code.installed');
    if (marker.read() != null) return;
    await _storage.delete(key: _key);
    await _storage.delete(key: _pairingKey);
    await _storage.delete(key: _clientDevTokenKey);
    await _storage.delete(key: _iosSignerTokenKey);
    marker.write('');
  }

  /// 重新安裝的記號只看一次（[load]、[loadPairing] 哪一個先讀都一樣）；出錯時下一次再看。
  Future<void>? _installChecked;
  Future<void> _checkInstall() => _installChecked ??= () async {
    try {
      await _forgetAfterReinstall();
    } catch (_) {
      _installChecked = null;
      rethrow;
    }
  }();

  /// 讀鑰匙圈裡的一項；鑰匙圈用不了時讀 App 資料夾裡的 [name]。
  Future<String?> _read(String key, String name) async {
    final file = await _open(name);
    String? text;
    try {
      await _checkInstall();
      text = await _storage.read(key: key);
    } on PlatformException catch (error) {
      if (!missingEntitlement(error)) rethrow;
      _inFile = true;
      return file.read();
    }
    if (text == null || text.isEmpty) {
      // 之前鑰匙圈用不了、存在檔案裡，現在能用了（重新簽名過）：搬進鑰匙圈，檔案清空。
      final saved = file.read();
      if (saved != null && saved.isNotEmpty) {
        await _storage.write(key: key, value: saved);
        file.write('');
        text = saved;
      }
    }
    return text;
  }

  /// 寫進鑰匙圈；[text] 是 null 時刪掉那一項。鑰匙圈用不了時寫 App 資料夾裡的 [name]（刪掉是寫成空的）。
  Future<void> _write(String key, String name, String? text) async {
    if (!_inFile) {
      try {
        if (text == null) {
          await _storage.delete(key: key);
        } else {
          await _storage.write(key: key, value: text);
        }
        return;
      } on PlatformException catch (error) {
        if (!missingEntitlement(error)) rethrow;
        _inFile = true;
      }
    }
    (await _open(name)).write(text ?? '');
  }

  @override
  Future<List<Server>> load() async => _decode(await _read(_key, _serversFile));

  @override
  Future<void> save(List<Server> servers) => _write(_key, _serversFile, _encode(servers));

  @override
  Future<PairingProgress?> loadPairing() async => _decodePairing(await _read(_pairingKey, _pairingFile));

  @override
  Future<void> savePairing(PairingProgress? progress) =>
      _write(_pairingKey, _pairingFile, progress == null ? null : jsonEncode(progress.toJson()));

  @override
  Future<String?> loadClientDevToken() async {
    final text = await _read(_clientDevTokenKey, _clientDevTokenFile);
    return text == null || text.isEmpty ? null : text;
  }

  @override
  Future<void> saveClientDevToken(String? token) {
    final cleaned = token?.trim();
    return _write(_clientDevTokenKey, _clientDevTokenFile, cleaned == null || cleaned.isEmpty ? null : cleaned);
  }

  @override
  Future<String?> loadIosSignerToken() async {
    final text = await _read(_iosSignerTokenKey, _iosSignerTokenFile);
    return text == null || text.isEmpty ? null : text;
  }

  @override
  Future<void> saveIosSignerToken(String? token) {
    final cleaned = token?.trim();
    return _write(_iosSignerTokenKey, _iosSignerTokenFile, cleaned == null || cleaned.isEmpty ? null : cleaned);
  }
}

/// 網頁版：跟 React 網頁端一樣存在這個網站的 localStorage（瀏覽器沒有鑰匙圈；頁面不是 https 時也沒有 WebCrypto，
/// flutter_secure_storage 用不了）。進行中的配對照網頁端（pairing.ts）存在這個分頁的 sessionStorage：重新整理後接著登入，
/// 關掉分頁就沒了。
class BrowserStore implements ServerStore {
  Future<LocalFile> get _file => openLocal(_serversFile);

  @override
  Future<List<Server>> load() async => _decode((await _file).read());

  @override
  Future<void> save(List<Server> servers) async => (await _file).write(_encode(servers));

  @override
  Future<PairingProgress?> loadPairing() async => _decodePairing((await openSession(_pairingFile)).read());

  @override
  Future<void> savePairing(PairingProgress? progress) async =>
      (await openSession(_pairingFile)).write(progress == null ? '' : jsonEncode(progress.toJson()));

  @override
  Future<String?> loadClientDevToken() async => null;

  @override
  Future<void> saveClientDevToken(String? token) async {}

  @override
  Future<String?> loadIosSignerToken() async => null;

  @override
  Future<void> saveIosSignerToken(String? token) async {}

  @override
  bool get inFile => false;
}

class MemoryStore implements ServerStore {
  MemoryStore([List<Server>? servers, this._pairing, this._clientDevToken, this._iosSignerToken])
    : _servers = [...?servers];
  List<Server> _servers;
  PairingProgress? _pairing;
  String? _clientDevToken;
  String? _iosSignerToken;

  /// 測試用：當成鑰匙圈用不了、存在檔案裡。
  @override
  bool inFile = false;

  @override
  Future<List<Server>> load() async => [..._servers];

  @override
  Future<void> save(List<Server> servers) async => _servers = [...servers];

  @override
  Future<PairingProgress?> loadPairing() async => _pairing;

  @override
  Future<void> savePairing(PairingProgress? progress) async => _pairing = progress;

  @override
  Future<String?> loadClientDevToken() async {
    final token = _clientDevToken?.trim();
    return token == null || token.isEmpty ? null : token;
  }

  @override
  Future<void> saveClientDevToken(String? token) async {
    final cleaned = token?.trim();
    _clientDevToken = cleaned == null || cleaned.isEmpty ? null : cleaned;
  }

  @override
  Future<String?> loadIosSignerToken() async {
    final token = _iosSignerToken?.trim();
    return token == null || token.isEmpty ? null : token;
  }

  @override
  Future<void> saveIosSignerToken(String? token) async {
    final cleaned = token?.trim();
    _iosSignerToken = cleaned == null || cleaned.isEmpty ? null : cleaned;
  }
}

/// 記住的伺服器清單。不記住此設備時只留在記憶體，App 關掉就沒了（跟網頁端關掉分頁一樣）。
class Servers extends ChangeNotifier {
  Servers(this._store, {this.adopt, this.forgotten});

  final ServerStore _store;

  /// 讀取本機鑰匙圈中的用戶端開發版 GitHub 訪問權杖。
  Future<String?> loadClientDevToken() => _store.loadClientDevToken();

  /// 儲存或清除本機鑰匙圈中的用戶端開發版 GitHub 訪問權杖。
  Future<void> saveClientDevToken(String? token) => _store.saveClientDevToken(token);

  /// 讀取本機鑰匙圈中的 iOS 開發版自建簽名服務訪問權杖。
  Future<String?> loadIosSignerToken() => _store.loadIosSignerToken();

  /// 儲存或清除本機鑰匙圈中的 iOS 開發版自建簽名服務訪問權杖。
  Future<void> saveIosSignerToken(String? token) => _store.saveIosSignerToken(token);

  /// 鑰匙圈用不了，憑據存在 App 資料夾裡的檔案（[ServerStore.inFile]）。
  bool get storedInFile => _store.inFile;

  /// 讀完記住的伺服器之後、登入頁或工作區出現之前呼叫：接手別處留下的登入（網頁版是 React 網頁端留在這個網站的，見
  /// state/react_handoff.dart）。傳回的那一台當成記住的加進來；null 是沒有接手。
  final Future<Server?> Function(List<Server> saved)? adopt;

  /// 一台不再記在這台裝置上（移除、關掉「记住此设备」、不記住地登入）之後呼叫：網頁版一併拿掉 React 留下的憑據與草稿。
  final void Function(Server server)? forgotten;
  List<Server> _list = [];
  bool _loaded = false;

  List<Server> get list => List.unmodifiable(_list);
  bool get loaded => _loaded;

  /// 登入頁進行中的配對（pages/login.dart 的 PairPhone）：鑰匙與領到還沒確認可用的憑據。跟記住的伺服器存在同一個地方，
  /// App 重新打開時登入頁接著登入；對應網頁端存在分頁裡的 tap-code.pairing（pairing.ts 的 saveProgress）。
  PairingProgress? _pairing;
  PairingProgress? get pairing => _pairing;

  /// [address]（整理過的網址）、[code] 與同一信任邊界（含路徑句柄）的這一次配對進度；沒有、不是這一次的是 null。
  PairingProgress? pairingFor(
    String address,
    String code, {
    String? routeType,
    String? routeKey,
    String? spkiSha256,
    String? routeHandle,
  }) {
    final saved = _pairing;
    return saved != null &&
            saved.matches(
              address,
              code,
              routeType: routeType,
              routeKey: routeKey,
              spkiSha256: spkiSha256,
              routeHandle: routeHandle,
            )
        ? saved
        : null;
  }

  /// 存下進度（做好鑰匙、領到憑據時）。存不進去只是重新打開之後不能接著做，照樣配對（網頁端 saveProgress 也是）。
  Future<void> keepPairing(PairingProgress progress) async {
    _pairing = progress;
    try {
      await _store.savePairing(progress);
    } catch (error) {
      debugPrint('保存配对进度失败：$error');
    }
  }

  /// 清掉進度（登入了、改用別的方式登入、後端說這次配對不行）。
  Future<void> dropPairing() async {
    _pairing = null;
    try {
      await _store.savePairing(null);
    } catch (error) {
      debugPrint('清除配对进度失败：$error');
    }
  }

  Server? get active => _list.where((server) => server.selected).firstOrNull ?? _list.firstOrNull;

  /// 儲存成功才通知工作區切換；失敗保留原選擇。
  Future<void> select(String id) async {
    if (active?.id == id || !_list.any((server) => server.id == id)) return;
    final previous = _list;
    _list = [for (final server in _list) server.copyWith(selected: server.id == id, off: false)];
    try {
      await _store.save([
        for (final server in _list)
          if (!_transient.contains(server.id)) server,
      ]);
    } catch (_) {
      _list = previous;
      rethrow;
    }
    notifyListeners();
  }

  Future<void> load() async {
    try {
      _list = await _store.load();
    } on Exception catch (error) {
      // 鑰匙圈讀不到（第一次安裝、裝置還沒解鎖過）：當成沒有記住的伺服器，重新登入。
      debugPrint('读取已保存的服务器失败：$error');
      _list = [];
    }
    try {
      final saved = await _store.loadPairing();
      // 只有鑰匙、早已過期的那一次不再接著做（PairingProgress.resumableAt），清掉。
      if (saved != null && !saved.resumableAt(clock.now())) {
        await _store.savePairing(null);
      } else {
        _pairing = saved;
      }
    } catch (error) {
      // 讀不到就從頭配對（只是不能接著上次那一次），不擋住登入頁。
      debugPrint('读取配对进度失败：$error');
      _pairing = null;
    }
    final adopt = this.adopt;
    if (adopt != null) {
      try {
        final server = await adopt([..._list]);
        if (server != null && !_list.any((item) => item.id == server.id)) {
          _list = [..._list, server];
          await _store.save(_list);
        }
      } catch (error) {
        // 接不過來就照舊（登入頁或原本記住的那幾台）。
        debugPrint('接手已有的登录失败：$error');
      }
    }
    _loaded = true;
    notifyListeners();
  }

  /// 移除一台（登入失效、使用者移除）：存著的憑據一併刪掉。
  Future<void> remove(String id) async {
    final removed = _list.where((item) => item.id == id).firstOrNull;
    _list = [
      for (final item in _list)
        if (item.id != id) item,
    ];
    _transient.remove(id);
    await _store.save([
      for (final item in _list)
        if (!_transient.contains(item.id)) item,
    ]);
    if (removed != null) forgotten?.call(removed);
    notifyListeners();
  }

  /// 沒記住的（只留在記憶體裡）。
  final _transient = <String>{};

  /// 這台裝置在那台的憑據記在鑰匙圈裡嗎（設定的「记住此设备」）。
  bool remembered(String id) => _list.any((item) => item.id == id) && !_transient.contains(id);

  /// 記住或不記住（設定的「记住此设备」：關掉時立刻從鑰匙圈刪掉，只留在記憶體，App 關掉就要重新登入）。
  Future<void> setRemember(String id, bool remember) async {
    if (!_list.any((item) => item.id == id) || remembered(id) == remember) return;
    if (remember) {
      _transient.remove(id);
    } else {
      _transient.add(id);
    }
    await _store.save([
      for (final item in _list)
        if (!_transient.contains(item.id)) item,
    ]);
    if (!remember) forgotten?.call(_list.firstWhere((item) => item.id == id));
    notifyListeners();
  }

  /// 改一台存著的名稱、圖示與憑據，只更改這台裝置的記錄。
  Future<void> update(String id, Server Function(Server server) change) async {
    if (!_list.any((item) => item.id == id)) return;
    _list = [for (final item in _list) item.id == id ? change(item) : item];
    await _store.save([
      for (final item in _list)
        if (!_transient.contains(item.id)) item,
    ]);
    notifyListeners();
  }

  /// 為已記住的伺服器合併或更新一條已通過授權驗證的路徑（不建立重複伺服器，不覆寫既有手動網址）。
  Future<void> upsertRoute(
    String id,
    ServerRoute route, {
    required RouteBindingProof proof,
    String? newToken,
    String? newDevice,
    bool selectRoute = false,
  }) => update(
    id,
    (server) => server.mergeRoute(route, proof: proof, newToken: newToken, newDevice: newDevice, select: selectRoute),
  );

  /// 切換已保存伺服器的作用中路徑（例如從需要重新驗證的附近路徑切回手動網址），並通知工作區重建連線層。
  Future<void> selectRoute(String id, String routeKey) => update(id, (server) {
    if (server.routeByKey(routeKey) == null) {
      throw ArgumentError.value(routeKey, 'routeKey', '找不到指定的已驗證路徑');
    }
    return server.copyWith(activeRouteKey: routeKey);
  });

  /// 加入或換掉同一台（同一個 backendId）：重新登入保留原本的順序、選擇與既有已驗證路徑，不建多台同名伺服器。
  /// - 合併非手動路徑時一律保留原本的手動網址（[Server.address] 與 [ManualServerRoute]），絕不以 LAN／tailnet 位址覆寫；
  /// - 為既有伺服器合併任何非手動路徑時，必須提供有效的 [proof] 並遵守新憑據／句柄授權約束（第 5 節）；
  /// - 以手動網址重新登入時將作用中路徑重設回手動，避免仍卡在需要重新驗證的附近路徑。
  Future<void> add(Server server, {required bool remember, RouteBindingProof? proof}) async {
    final old = _list.where((item) => item.id == server.id).firstOrNull;
    if (old != null) {
      final hasRoutes = old.routes.isNotEmpty || server.routes.isNotEmpty;
      final incomingManual = server.routes.whereType<ManualServerRoute>().firstOrNull;
      final isIncomingManual = server.routes.isEmpty && server.address.isNotEmpty;
      final nextAddress = incomingManual != null
          ? incomingManual.address
          : isIncomingManual
          ? server.address
          : old.address;

      final baseRoutes = old.routes.isNotEmpty
          ? old.routes
          : (old.address.isNotEmpty ? [ManualServerRoute(address: old.address)] : const <ServerRoute>[]);
      final incomingRoutes = server.routes.isNotEmpty
          ? server.routes
          : (isIncomingManual ? [ManualServerRoute(address: server.address)] : const <ServerRoute>[]);

      // 合併非手動路徑至既有伺服器時，必須通過第 5 節授權證明檢核，禁止沿用舊 token 或繞過證明。
      final incomingNonManual = incomingRoutes.where((r) => r is! ManualServerRoute).toList();
      if (incomingNonManual.isNotEmpty) {
        if (proof == null) {
          throw StateError('為既有伺服器合併非手動路徑必須提供授權證明');
        }
        for (final route in incomingNonManual) {
          Server._verifyNonManualBinding(
            serverId: old.id,
            currentToken: old.token,
            existingRoutes: baseRoutes,
            incoming: route,
            proof: proof,
            newToken: server.token,
          );
        }
      }

      final mergedRoutes = hasRoutes ? _mergeRoutes(baseRoutes, incomingRoutes) : const <ServerRoute>[];
      // 以手動網址重新登入（未明確指定其他路徑）時，作用中路徑重設回手動，解除卡在附近路徑的狀態。
      final nextActiveRouteKey =
          server.activeRouteKey ??
          ((isIncomingManual || incomingManual != null) ? (hasRoutes ? 'manual' : null) : old.activeRouteKey);
      server = server.copyWith(
        address: nextAddress,
        selected: old.selected,
        icon: hasRoutes ? (server.icon ?? old.icon) : server.icon,
        routes: mergedRoutes,
        activeRouteKey: nextActiveRouteKey,
      );
    }
    _list = _list.any((item) => item.id == server.id)
        ? [for (final item in _list) item.id == server.id ? server : item]
        : [..._list, server];
    if (remember) {
      _transient.remove(server.id);
    } else {
      _transient.add(server.id);
    }
    await _store.save([
      for (final item in _list)
        if (!_transient.contains(item.id)) item,
    ]);
    if (!remember) forgotten?.call(server);
    notifyListeners();
  }
}
