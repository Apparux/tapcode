// 測試專用的連線引導假橋接實作（不打包進正式 App，供單元與黃金截圖測試注入使用）。
// 支援控制 inspect／confirmGroup／verifyPin 的完成時機（測試取消與候選變更競態）、
// 模擬 pinnedVerified=false、pin_mismatch、local_network_denied 與已驗證 SAN 主機名。
import 'dart:async';

import 'package:tap_code/logic/nearby_fingerprint.dart';
import 'package:tap_code/platform/connect_bridge.dart';

class FakeConnectBridge implements ConnectBridge {
  FakeConnectBridge({
    this.capabilities = const ConnectCapabilities(embeddedTailnet: false, bonjour: true, pinnedTLS: true),
    FakeNearbyBridge? nearby,
    FakeTailnetBridge? tailnet,
  }) : nearby = nearby ?? FakeNearbyBridge(),
       tailnet = tailnet ?? FakeTailnetBridge();

  @override
  final ConnectCapabilities capabilities;

  @override
  final FakeNearbyBridge nearby;

  @override
  final FakeTailnetBridge tailnet;
}

class FakeNearbyBridge implements NearbyBridge {
  FakeNearbyBridge({
    List<NearbyCandidate> initialCandidates = const [],
    Map<String, String> fingerprintsByServiceId = const {},
    Map<String, String> verifiedHostsByServiceId = const {},
    this.browseError,
    this.inspectError,
    this.finalHandshakeError,
    this.finalPinnedVerified = true,
    this.qrPinnedVerified = true,
    this.omitRouteHandle = false,
    this.omitOrigin = false,
    this.qrVerifyError,
    this.inspectGate,
    this.confirmGate,
    this.verifyPinGate,
  }) : _candidates = [...initialCandidates],
       fingerprintsByServiceId = {...fingerprintsByServiceId},
       verifiedHostsByServiceId = {...verifiedHostsByServiceId};

  List<NearbyCandidate> _candidates;

  /// 各 `serviceId` 對應的 base64url SPKI SHA-256 指紋。
  final Map<String, String> fingerprintsByServiceId;

  /// 各 `serviceId` 經正式釘選握手核對後的 SAN／`.local` 服務主機名（非未簽名 Bonjour 廣播名稱）。
  final Map<String, String> verifiedHostsByServiceId;

  ConnectBridgeException? browseError;
  ConnectBridgeException? inspectError;
  ConnectBridgeException? finalHandshakeError;
  ConnectBridgeException? qrVerifyError;

  /// 控制第 8 組完成時原生端回傳的 `pinnedVerified`（測試 false 時拒絕進入配對）。
  bool finalPinnedVerified;

  /// 控制 QR `verifyPin` 回傳的 `pinnedVerified`（測試 false 時拒絕進入配對）。
  bool qrPinnedVerified;

  /// 測試原生橋接未簽發 routeHandle 時，前端必須拒絕進入配對。
  bool omitRouteHandle;

  /// 測試原生橋接未回傳合法 origin 時，前端必須拒絕進入配對。
  bool omitOrigin;

  /// 測試用閘門：不為 null 時讓 `inspect`／`confirmGroup`／`verifyPin` 暫停等待此 Future 完成。
  Future<void> Function(NearbyCandidate candidate)? inspectGate;
  Future<void> Function(String probeId, int groupIndex)? confirmGate;
  Future<void> Function(String probeId)? verifyPinGate;

  StreamController<List<NearbyCandidate>>? _controller;
  int _probeCounter = 0;
  int _handleCounter = 0;
  final Map<String, ({NearbyProbeResult probe, Set<int> confirmed})> _probes = {};

  /// 核發過的路徑句柄與其綁定的 `(serviceId, address, spkiSha256)`；pin 或候選位址改變後 [isHandleValid] 回 false。
  final Map<String, ({String serviceId, String address, String spkiSha256})> issuedHandles = {};

  /// 測試稽核紀錄。
  int browseCount = 0;
  int stopCount = 0;
  final List<String> inspectedServiceIds = [];
  final List<({String probeId, int groupIndex, String groupValue})> confirmedCalls = [];
  final List<({String probeId, String expectedSpkiSha256})> verifyPinCalls = [];
  final List<String> abortedProbeIds = [];

  String? _issueHandle(NearbyProbeResult probe) {
    if (omitRouteHandle) return null;
    _handleCounter++;
    final handle = 'nearby-handle-$_handleCounter';
    issuedHandles[handle] = (serviceId: probe.serviceId, address: probe.address, spkiSha256: probe.spkiSha256);
    return handle;
  }

  /// 檢查句柄是否仍與目前候選位址與指紋一致（pin 或候選改變後失效）。
  bool isHandleValid(String handle) {
    final bound = issuedHandles[handle];
    if (bound == null) return false;
    if (fingerprintsByServiceId[bound.serviceId] != bound.spkiSha256) return false;
    return _candidates.any((item) => item.serviceId == bound.serviceId && item.authority == bound.address);
  }

  void emitCandidates(List<NearbyCandidate> next) {
    _candidates = [...next];
    final controller = _controller;
    if (controller != null && !controller.isClosed) {
      controller.add(List<NearbyCandidate>.unmodifiable(_candidates));
    }
  }

  void emitBrowseError(ConnectBridgeException error) {
    final controller = _controller;
    if (controller != null && !controller.isClosed) {
      controller.addError(error);
    }
  }

  String _verifiedHostOf(NearbyProbeResult probe) =>
      verifiedHostsByServiceId[probe.serviceId] ?? 'tap-${probe.serviceId}.local';

  @override
  Stream<List<NearbyCandidate>> browse() {
    browseCount++;
    _controller?.close();
    final controller = StreamController<List<NearbyCandidate>>.broadcast();
    _controller = controller;
    Future<void>.microtask(() {
      if (controller.isClosed) return;
      final error = browseError;
      if (error != null) {
        controller.addError(error);
      } else {
        controller.add(List<NearbyCandidate>.unmodifiable(_candidates));
      }
    });
    return controller.stream;
  }

  @override
  Future<void> stop() async {
    stopCount++;
    await _controller?.close();
    _controller = null;
  }

  @override
  Future<NearbyProbeResult> inspect(NearbyCandidate candidate) async {
    inspectedServiceIds.add(candidate.serviceId);
    if (inspectGate case final gate?) {
      await gate(candidate);
    }
    final error = inspectError;
    if (error != null) throw error;
    final spki = fingerprintsByServiceId[candidate.serviceId];
    if (spki == null) {
      throw ConnectBridgeException(ConnectErrorCode.peerUnreachable);
    }
    _probeCounter++;
    final probe = NearbyProbeResult(
      probeId: 'probe-$_probeCounter',
      serviceId: candidate.serviceId,
      instanceName: candidate.instanceName,
      address: candidate.authority,
      spkiSha256: spki,
    );
    _probes[probe.probeId] = (probe: probe, confirmed: <int>{});
    return probe;
  }

  @override
  Future<NearbyGroupConfirmation> confirmGroup({
    required String probeId,
    required int groupIndex,
    required String groupValue,
  }) async {
    if (confirmGate case final gate?) {
      await gate(probeId, groupIndex);
    }
    final entry = _probes[probeId];
    if (entry == null) {
      throw ConnectBridgeException(ConnectErrorCode.pinMismatch);
    }
    // 嚴格要求依序確認：未確認前面的組別前不允許跳組。
    if (groupIndex != entry.confirmed.length ||
        groupIndex < 0 ||
        groupIndex >= fingerprintGroupCount ||
        entry.probe.groups[groupIndex] != groupValue) {
      _probes.remove(probeId);
      throw ConnectBridgeException(ConnectErrorCode.pinMismatch);
    }
    confirmedCalls.add((probeId: probeId, groupIndex: groupIndex, groupValue: groupValue));
    entry.confirmed.add(groupIndex);
    final allConfirmed = entry.confirmed.length == fingerprintGroupCount;
    // 約定 1：confirmGroup 是中間步驟，絕不核發 routeHandle 或 origin。
    return NearbyGroupConfirmation(
      probeId: probeId,
      groupIndex: groupIndex,
      confirmedCount: entry.confirmed.length,
      allConfirmed: allConfirmed,
    );
  }

  @override
  Future<NearbyPinVerificationResult> verifyPin({required String probeId, required String expectedSpkiSha256}) async {
    if (verifyPinGate case final gate?) {
      await gate(probeId);
    }
    verifyPinCalls.add((probeId: probeId, expectedSpkiSha256: expectedSpkiSha256));
    final entry = _probes[probeId];
    if (entry == null) {
      throw ConnectBridgeException(ConnectErrorCode.pinMismatch);
    }
    final isManual = entry.confirmed.length == fingerprintGroupCount;
    if (isManual && finalHandshakeError != null) {
      _probes.remove(probeId);
      throw finalHandshakeError!;
    }
    if (!isManual && qrVerifyError != null) {
      _probes.remove(probeId);
      throw qrVerifyError!;
    }
    final normalized = normalizeSpkiSha256Base64Url(expectedSpkiSha256, allowPadding: false);
    if (normalized == null || entry.probe.spkiSha256 != normalized) {
      _probes.remove(probeId);
      throw ConnectBridgeException(ConnectErrorCode.pinMismatch);
    }
    final verified = isManual ? finalPinnedVerified : qrPinnedVerified;
    final routeHandle = verified ? _issueHandle(entry.probe) : null;
    final origin = verified && !omitOrigin ? 'https://${entry.probe.address}' : null;
    return NearbyPinVerificationResult(
      probeId: probeId,
      spkiSha256: entry.probe.spkiSha256,
      pinnedVerified: verified,
      routeHandle: routeHandle,
      origin: origin,
      verifiedServiceHost: verified ? _verifiedHostOf(entry.probe) : null,
      verifiedAddress: verified ? entry.probe.address : null,
    );
  }

  @override
  Future<void> abort(String probeId) async {
    abortedProbeIds.add(probeId);
    _probes.remove(probeId);
  }
}

class FakeTailnetBridge implements TailnetBridge {
  FakeTailnetBridge({
    TailnetStatus initialStatus = TailnetStatus.off,
    List<TailnetPeer> initialPeers = const [],
    this.authUrl = 'https://login.tailscale.com/a/example-auth',
    this.networkId = 'tailnet-demo',
  }) : _status = initialStatus,
       _peers = [...initialPeers];

  TailnetStatus _status;
  final List<TailnetPeer> _peers;
  final String authUrl;
  final String networkId;

  int startCount = 0;
  int loginCount = 0;
  int closeCount = 0;
  int logoutCount = 0;

  @override
  Future<TailnetStatus> start() async {
    startCount++;
    if (_status.state == TailnetState.off || _status.state == TailnetState.suspended) {
      _status = TailnetStatus(state: TailnetState.needsLogin, authUrl: authUrl);
    }
    return _status;
  }

  @override
  Future<TailnetStatus> login() async {
    loginCount++;
    _status = TailnetStatus(state: TailnetState.online, networkId: networkId, selfNodeName: 'tap-code-ios-test');
    return _status;
  }

  @override
  Future<TailnetStatus> status() async => _status;

  @override
  Future<List<TailnetPeer>> peers() async {
    if (_status.state != TailnetState.online) {
      throw ConnectBridgeException(ConnectErrorCode.needsLogin);
    }
    return List<TailnetPeer>.unmodifiable(_peers);
  }

  @override
  Future<void> close() async {
    closeCount++;
    if (_status.state == TailnetState.online) {
      _status = TailnetStatus(state: TailnetState.suspended, networkId: _status.networkId);
    } else {
      _status = TailnetStatus.off;
    }
  }

  @override
  Future<void> logout() async {
    logoutCount++;
    _status = TailnetStatus.off;
  }
}
