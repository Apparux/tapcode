// 原生連線引導橋接的 Dart 介面：
// - capabilities → {embeddedTailnet, bonjour, pinnedTLS}
// - nearby.browse / stop / inspect / confirmGroup / verifyPin / abort
// - tailnet.start / login / status / peers / close / logout
// 注意：transport.* 由另一條任務線獨立實作，本檔案不定義或重疊 transport 介面。
// 正式版預設使用 [UnsupportedConnectBridge]（回傳不支援，確保入口與掃碼行為受發佈閘門控制）；
// 測試用假實作位於 app/test/fake_connect_bridge.dart，不打包進正式 App。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../logic/nearby_fingerprint.dart';

/// 原生連線橋接的結構化錯誤碼。
abstract final class ConnectErrorCode {
  static const unsupported = 'unsupported';
  static const unauthorized = 'unauthorized';
  static const directAdminRequired = 'direct_admin_required';
  static const directConnectionRequired = 'direct_connection_required';
  static const originDenied = 'origin_denied';
  static const invalidRequest = 'invalid_request';
  static const invalidInterface = 'invalid_interface';
  static const invalidRoute = 'invalid_route';
  static const portInUse = 'port_in_use';
  static const revisionChanged = 'revision_changed';
  static const routeUnavailable = 'route_unavailable';
  static const tlsUnavailable = 'tls_unavailable';
  static const broadcastUnavailable = 'broadcast_unavailable';
  static const storageUnavailable = 'storage_unavailable';
  static const pairGenerationChanged = 'pair_generation_changed';
  static const needsLogin = 'needs_login';
  static const peerUnreachable = 'peer_unreachable';
  static const serveUnverified = 'serve_unverified';
  static const localNetworkDenied = 'local_network_denied';
  static const pinMismatch = 'pin_mismatch';
  static const pairExpired = 'pair_expired';
}

/// 將結構化錯誤碼對應為簡體中文使用者文案。
/// 錯誤文案絕不列出完整狀態或 URL fragment。
String connectErrorMessage(String code, {String? fallback}) => switch (code) {
  ConnectErrorCode.unauthorized => '访问凭据无效或已被撤销',
  ConnectErrorCode.directAdminRequired || ConnectErrorCode.directConnectionRequired => '请通过已验证的直接连接管理附近连接',
  ConnectErrorCode.originDenied => '此网页来源未获允许',
  ConnectErrorCode.invalidRequest => '请求格式有误',
  ConnectErrorCode.invalidInterface => '请选择可用的局域网接口',
  ConnectErrorCode.invalidRoute => '请选择有效的连接方式',
  ConnectErrorCode.portInUse => '端口已被占用，未更改原有服务',
  ConnectErrorCode.revisionChanged => '设置已变化，请刷新后重试',
  ConnectErrorCode.routeUnavailable => '所选连接方式当前不可用',
  ConnectErrorCode.tlsUnavailable => '无法安全开启附近连接',
  ConnectErrorCode.broadcastUnavailable => '当前网络无法发布附近服务',
  ConnectErrorCode.storageUnavailable => '无法保存附近连接设置',
  ConnectErrorCode.pairGenerationChanged => '附近连接已更改，请重新配对',
  ConnectErrorCode.needsLogin => '请登录 Tailscale',
  ConnectErrorCode.peerUnreachable => '无法连接所选设备，请检查网络及访问权限',
  ConnectErrorCode.serveUnverified => '未确认此地址指向执行内核',
  ConnectErrorCode.localNetworkDenied => '请在系统设置中允许访问本地网络',
  ConnectErrorCode.pinMismatch => '服务器指纹不一致，已停止连接。请在可信设备重新核对，或重新扫描配对码',
  ConnectErrorCode.pairExpired => '配对码已过期，请重新生成',
  ConnectErrorCode.unsupported => '当前设备暂不支持此连接方式',
  _ => fallback != null && fallback.isNotEmpty ? fallback : '连接失败，请稍后重试',
};

/// 原生橋接回傳的結構化失敗（`{code, error}`）。
@immutable
class ConnectBridgeException implements Exception {
  ConnectBridgeException(this.code, {String? message}) : message = message ?? connectErrorMessage(code);

  final String code;
  final String message;

  @override
  String toString() => 'ConnectBridgeException($code: $message)';
}

/// 原生連線引導能力旗標：`capabilities → {embeddedTailnet, bonjour, pinnedTLS}`。
@immutable
class ConnectCapabilities {
  const ConnectCapabilities({this.embeddedTailnet = false, this.bonjour = false, this.pinnedTLS = false});

  static const unsupported = ConnectCapabilities();

  final bool embeddedTailnet;
  final bool bonjour;
  final bool pinnedTLS;

  /// 「附近」入口僅在 Bonjour 發現與原生 TLS 釘選同時可用時開放。
  bool get supportsNearby => bonjour && pinnedTLS;

  /// 內建 Tailscale 入口是否可用。
  bool get supportsTailnet => embeddedTailnet;

  /// 是否已開放任一連線引導能力（作為共同發佈閘門，含掃碼頁對新版 App link 的處理）。
  bool get any => supportsNearby || supportsTailnet;

  Map<String, bool> toJson() => {'embeddedTailnet': embeddedTailnet, 'bonjour': bonjour, 'pinnedTLS': pinnedTLS};

  @override
  bool operator ==(Object other) =>
      other is ConnectCapabilities &&
      other.embeddedTailnet == embeddedTailnet &&
      other.bonjour == bonjour &&
      other.pinnedTLS == pinnedTLS;

  @override
  int get hashCode => Object.hash(embeddedTailnet, bonjour, pinnedTLS);
}

/// Bonjour 發現的一台「附近」候選主機（廣播未簽名，一律標記為待驗證）。
@immutable
class NearbyCandidate {
  const NearbyCandidate({
    required this.serviceId,
    required this.instanceName,
    required this.host,
    required this.port,
    this.protocolVersion = 1,
    this.tls = true,
  });

  /// Bonjour 服務識別。
  final String serviceId;

  /// 廣播實例名稱（例如 `Tap-Code-8K2M`；未簽名，不可作為已驗名稱持久化）。
  final String instanceName;

  /// 廣播解析出的主機位址（IPv4、IPv6 或 `.local` 主機名）。
  final String host;

  /// LAN TLS listener 端口。
  final int port;

  /// TXT 的 `v=1` 發現協定版本。
  final int protocolVersion;

  /// TXT 的 `tls=1`。
  final bool tls;

  /// 顯示用位址（IPv6 自動加方括號）。
  String get authority {
    final formattedHost = host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
    return '$formattedHost:$port';
  }

  /// 顯示用 HTTPS 根位址（僅用於無憑據探測與通過釘選後的配對連線）。
  String get baseUrl => 'https://$authority';

  /// 候選識別鍵（用於比對候選服務或位址是否改變，不依賴橋接探測回傳格式）。
  String get identityKey => '$serviceId|$authority';

  @override
  bool operator ==(Object other) =>
      other is NearbyCandidate &&
      other.serviceId == serviceId &&
      other.instanceName == instanceName &&
      other.host == host &&
      other.port == port &&
      other.protocolVersion == protocolVersion &&
      other.tls == tls;

  @override
  int get hashCode => Object.hash(serviceId, instanceName, host, port, protocolVersion, tls);
}

/// `nearby.inspect` 回傳結果：僅含無憑據 TLS 握手取得的候選指紋與短期 `probeId`，絕不含業務資料。
@immutable
class NearbyProbeResult {
  NearbyProbeResult({
    required this.probeId,
    required this.serviceId,
    required this.instanceName,
    required this.address,
    required String spkiSha256,
    this.algorithm = 'SHA-256 (SPKI)',
  }) : spkiSha256 = normalizeSpkiSha256Base64Url(spkiSha256) ?? (throw ArgumentError.value(spkiSha256, 'spkiSha256')),
       groups = fingerprintGroupsFromBase64Url(spkiSha256)!;

  /// 本次無憑據探測的短期識別，供 `confirmGroup`、`verifyPin` 與 `abort` 核對。
  final String probeId;
  final String serviceId;
  final String instanceName;
  final String address;

  /// 正規化後的無填充 base64url SPKI SHA-256。
  final String spkiSha256;

  /// 演算法名稱（顯示於候選核對頁）。
  final String algorithm;

  /// 由 [spkiSha256] 同一份 32 bytes 編成的 8 組大寫十六進位字元（每組 8 碼）。
  final List<String> groups;
}

/// `nearby.confirmGroup` 單組確認回應（中間步驟，絕不核發 `routeHandle` 或 `origin`）。
@immutable
class NearbyGroupConfirmation {
  const NearbyGroupConfirmation({
    required this.probeId,
    required this.groupIndex,
    required this.confirmedCount,
    required this.allConfirmed,
  });

  final String probeId;
  final int groupIndex;
  final int confirmedCount;
  final bool allConfirmed;
}

/// `nearby.verifyPin`（人工核對全部 8 組後或 QR 掃碼後的最後一次正式釘選握手）結果。
/// 唯有 [pinnedVerified] 為 true 且同時具備非空 [routeHandle]、[origin] 與 [verifiedServiceHost] 才允許進入配對。
@immutable
class NearbyPinVerificationResult {
  const NearbyPinVerificationResult({
    required this.probeId,
    required this.spkiSha256,
    required this.pinnedVerified,
    this.routeHandle,
    this.origin,
    this.verifiedServiceHost,
    this.verifiedAddress,
  });

  final String probeId;
  final String spkiSha256;

  /// 唯有為 true 且含已核對的 [routeHandle]、[origin] 與 [verifiedServiceHost] 時，才允許進入配對流程。
  final bool pinnedVerified;

  /// 原生橋接完成正式釘選握手後核發的不透明路徑句柄，僅存於本次執行期記憶體，供 [BridgeRoute] 透過 `transportFor` 使用。
  /// 生命週期與短期探測 `probeId` 獨立分開：[NearbyBridge.abort] 只釋放探測會話，不得使已核發的 `routeHandle` 失效；
  /// 句柄僅由 `closeRoute`、換鑰、候選位址變更或 App 結束來結束。
  final String? routeHandle;

  /// 正式釘選握手核對綁定的完整 HTTPS origin（例如 `https://192.168.1.24:3443`）；不寫入 `Server.address`。
  final String? origin;

  /// 經正式釘選握手核對過的憑證 SAN／`.local` 服務主機名（非未簽名 Bonjour 廣播名稱）。
  final String? verifiedServiceHost;

  /// 經正式釘選握手實際連線的服務位址（`host:port`）。
  final String? verifiedAddress;
}

/// 「附近」原生橋接控制介面（`nearby.browse/stop/inspect/confirmGroup/verifyPin/abort`）。
abstract class NearbyBridge {
  /// 開始瀏覽 `_tap-code._tcp.local.`，持續送出目前發現的候選清單。
  Stream<List<NearbyCandidate>> browse();

  /// 停止瀏覽 Bonjour 服務並釋放瀏覽器資源。
  Future<void> stop();

  /// 對選中的候選執行無憑據 TLS 探測，回傳葉憑證 SPKI SHA-256 指紋與短期 `probeId`。
  Future<NearbyProbeResult> inspect(NearbyCandidate candidate);

  /// 人工逐組核對專用：回報使用者依序確認了第 [groupIndex] 組（0..7）與該組 8 位十六進位字串 [groupValue]。
  /// 此步驟僅更新逐組確認進度，絕不核發 `routeHandle` 或 `origin`；完成全部 8 組後須另行呼叫 [verifyPin] 執行正式釘選握手。
  Future<NearbyGroupConfirmation> confirmGroup({
    required String probeId,
    required int groupIndex,
    required String groupValue,
  });

  /// 人工完成全部 8 組確認或 QR 掃碼驗證後共用的最後一次正式釘選握手：
  /// 將 [expectedSpkiSha256] 交由原生端建立獨立的釘選連線（不重用未驗證探測通道、不冒充人工逐組確認），
  /// 核對憑證用途、有效期與服務名稱，通過後核發獨立於 `probeId` 的 `{routeHandle, origin}`。
  Future<NearbyPinVerificationResult> verifyPin({required String probeId, required String expectedSpkiSha256});

  /// 釋放該次無憑據探測 `probeId` 並丟棄其暫存指紋與進度（用於「不一致」、取消、候選變更、離開頁面或配對完成後收尾）。
  /// 契約約定：中止探測絕不影響已由 [verifyPin] 成功核發的 `routeHandle`；連線句柄由 `closeRoute`、換鑰或 App 重啟結束。
  Future<void> abort(String probeId);
}

/// 內建 tailnet 狀態列舉。
enum TailnetState { off, needsLogin, authorizing, online, suspended, error }

/// `tailnet.status` 回傳狀態。
@immutable
class TailnetStatus {
  const TailnetStatus({
    required this.state,
    this.networkId,
    this.authUrl,
    this.selfNodeName,
    this.errorCode,
    this.errorMessage,
  });

  static const off = TailnetStatus(state: TailnetState.off);

  final TailnetState state;
  final String? networkId;
  final String? authUrl;
  final String? selfNodeName;
  final String? errorCode;
  final String? errorMessage;
}

/// `tailnet.peers` 回傳的最小同儕投影（`{id, name, dnsName, online, tags}`）。
@immutable
class TailnetPeer {
  const TailnetPeer({
    required this.id,
    required this.name,
    required this.dnsName,
    required this.online,
    this.tags = const [],
  });

  final String id;
  final String name;
  final String dnsName;
  final bool online;
  final List<String> tags;

  @override
  bool operator ==(Object other) =>
      other is TailnetPeer &&
      other.id == id &&
      other.name == name &&
      other.dnsName == dnsName &&
      other.online == online &&
      listEquals(other.tags, tags);

  @override
  int get hashCode => Object.hash(id, name, dnsName, online, Object.hashAll(tags));
}

/// 內建 tailnet 原生橋接控制介面（`tailnet.start/login/status/peers/close/logout`）。
abstract class TailnetBridge {
  Future<TailnetStatus> start();
  Future<TailnetStatus> login();
  Future<TailnetStatus> status();
  Future<List<TailnetPeer>> peers();
  Future<void> close();
  Future<void> logout();
}

/// 原生連線引導橋接總入口（不含 `transport.*`）。
abstract class ConnectBridge {
  ConnectCapabilities get capabilities;
  NearbyBridge get nearby;
  TailnetBridge get tailnet;
}

/// 正式版預設實作：尚未接入原生 Bonjour／TLS 釘選／tsnet，一律回傳不支援，確保正式版不顯示入口。
class UnsupportedConnectBridge implements ConnectBridge {
  const UnsupportedConnectBridge();

  @override
  ConnectCapabilities get capabilities => ConnectCapabilities.unsupported;

  @override
  NearbyBridge get nearby => const _UnsupportedNearbyBridge();

  @override
  TailnetBridge get tailnet => const _UnsupportedTailnetBridge();
}

class _UnsupportedNearbyBridge implements NearbyBridge {
  const _UnsupportedNearbyBridge();

  ConnectBridgeException _fail() => ConnectBridgeException(ConnectErrorCode.unsupported);

  @override
  Stream<List<NearbyCandidate>> browse() => Stream<List<NearbyCandidate>>.error(_fail());

  @override
  Future<void> stop() async {}

  @override
  Future<NearbyProbeResult> inspect(NearbyCandidate candidate) => Future<NearbyProbeResult>.error(_fail());

  @override
  Future<NearbyGroupConfirmation> confirmGroup({
    required String probeId,
    required int groupIndex,
    required String groupValue,
  }) => Future<NearbyGroupConfirmation>.error(_fail());

  @override
  Future<NearbyPinVerificationResult> verifyPin({required String probeId, required String expectedSpkiSha256}) =>
      Future<NearbyPinVerificationResult>.error(_fail());

  @override
  Future<void> abort(String probeId) async {}
}

class _UnsupportedTailnetBridge implements TailnetBridge {
  const _UnsupportedTailnetBridge();

  ConnectBridgeException _fail() => ConnectBridgeException(ConnectErrorCode.unsupported);

  @override
  Future<TailnetStatus> start() => Future<TailnetStatus>.error(_fail());

  @override
  Future<TailnetStatus> login() => Future<TailnetStatus>.error(_fail());

  @override
  Future<TailnetStatus> status() => Future<TailnetStatus>.value(TailnetStatus.off);

  @override
  Future<List<TailnetPeer>> peers() => Future<List<TailnetPeer>>.error(_fail());

  @override
  Future<void> close() async {}

  @override
  Future<void> logout() async {}
}

/// 測試可替換的連線橋接；正式版維持 null，[connectBridge] 一律回傳 [UnsupportedConnectBridge]。
@visibleForTesting
ConnectBridge? debugConnectBridge;

/// 目前生效的連線引導橋接。
ConnectBridge get connectBridge => debugConnectBridge ?? const UnsupportedConnectBridge();

/// 是否已注入自訂連線引導橋接（供連線層統一對齊能力來源使用）。
bool get hasCustomConnectBridge => debugConnectBridge != null;

/// 「附近」入口是否應該顯示：正式版因橋接回傳不支援，固定為 false。
bool nearbyConnectEntryVisible([ConnectBridge? bridge]) => (bridge ?? connectBridge).capabilities.supportsNearby;
