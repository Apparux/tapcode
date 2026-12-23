// 局域網「附近」連線引導與人工逐組核對指紋流程：
// - 正式版橋接 [UnsupportedConnectBridge] 回傳不支援，因此 [nearbyConnectEntryVisible] 為 false，不顯示入口。
// - 依 [UiScale.mobileOf] 經 [showSheet] 決定呈現方式：手機自右側推入全螢幕頁面（不用底部彈出）；電腦為置中對話框。
// - 未知主機提供「扫描配对码」與「逐组核对指纹」兩條路徑。
// - 逐組核對：64 個大寫十六進位字元分 8 組、每組 8 碼、等寬字型、窄螢幕只在組間換行；嚴格依序聚焦「第 N 组，共 8 组」，
//   每組選「本组一致」或「不一致」；不預勾、無全部確認，點擊格子僅檢視、複製或貼上不推進；8 組都確認且完成正式釘選握手才可進入配對。
// - 每次開始探測遞增世代編號，取消、按「不一致」、候選變更或離開頁面時一律立即 abort 並丟棄過時非同步結果。
// - 配對與後續連線一律以原生橋接核發的 routeHandle 經 `transportFor` 送出；橋接不支援時停在「已验证服务器指纹」，不退回直連。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/pairing.dart';
import '../api/transport.dart';
import '../logic/access_token.dart';
import '../logic/compat.dart';
import '../logic/nearby_fingerprint.dart';
import '../logic/pair_link.dart';
import '../platform/connect_bridge.dart';
import '../platform/platform.dart' show isWebApp;
import '../state/notice_feeds.dart' show ownClientVersion;
import '../state/servers.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart' show DocScroll;
import '../ui/controls.dart';
import '../ui/pairing_code_boxes.dart';
import '../ui/fingerprint_groups.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/secret_eye.dart' show SecretController;
import '../ui/sheet.dart';
import 'login.dart' show OnConnect, PairPhone, debugPairApi, describeConnectError, rememberNote;
import 'qr_scan.dart' show AppLinkScanner, appLinkScanner;
import 'settings/parts.dart' show SettingsSeg;

const _transparent = Color(0x00000000);

/// 驗證正式釘選握手回傳的 HTTPS origin（scheme 必須為 https 且含主機）。
String? _validHttpsOrigin(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.scheme != 'https' || uri.host.isEmpty || uri.hasQuery || uri.hasFragment) return null;
  if (uri.path.isNotEmpty && uri.path != '/') return null;
  final host = uri.host.contains(':') && !uri.host.startsWith('[') ? '[${uri.host}]' : uri.host;
  return uri.hasPort ? 'https://$host:${uri.port}' : 'https://$host';
}

bool _isIpLiteral(String host) {
  final bare = host.startsWith('[') && host.endsWith(']') ? host.substring(1, host.length - 1) : host;
  try {
    Uri.parseIPv4Address(bare);
    return true;
  } on FormatException {
    try {
      Uri.parseIPv6Address(bare);
      return true;
    } on FormatException {
      return false;
    }
  }
}

String _normalizeAuthority(String host, int port) {
  var bare = host.trim().toLowerCase();
  if (bare.startsWith('[') && bare.endsWith(']')) {
    bare = bare.substring(1, bare.length - 1);
  }
  while (bare.endsWith('.')) {
    bare = bare.substring(0, bare.length - 1);
  }
  final formatted = bare.contains(':') ? '[$bare]' : bare;
  return '$formatted:$port';
}

/// 核對 QR 的 authority 是否符合正式釘選握手已驗證的服務名稱（`.local:port`）或已驗證位址（IP:port）。
bool _matchesVerifiedAuthority(
  PairingAppLink link, {
  required String verifiedHost,
  required String verifiedOrigin,
  String? verifiedAddress,
}) {
  final target = _normalizeAuthority(link.host, link.port);
  final originUri = Uri.parse(verifiedOrigin);
  final originPort = originUri.hasPort ? originUri.port : 443;
  final allowed = <String>{
    _normalizeAuthority(originUri.host, originPort),
    _normalizeAuthority(verifiedHost, originPort),
  };
  if (verifiedAddress != null && verifiedAddress.isNotEmpty) {
    final addrUri = Uri.tryParse(verifiedAddress.contains('://') ? verifiedAddress : 'https://$verifiedAddress');
    if (addrUri != null && addrUri.host.isNotEmpty) {
      final addrPort = addrUri.hasPort ? addrUri.port : originPort;
      allowed.add(_normalizeAuthority(addrUri.host, addrPort));
      allowed.add(_normalizeAuthority(verifiedHost, addrPort));
    }
  }
  return allowed.contains(target);
}

/// 打開「附近服务器」連線引導面板；若目前平台橋接不支援 Bonjour 與 TLS 釘選（正式版目前狀態），不顯示任何頁面。
Future<void> showNearbyConnect(
  BuildContext context, {
  required OnConnect onConnect,
  void Function(Server server, bool remember, RouteBindingProof proof)? onConnectWithProof,
  ConnectBridge? bridge,
  Servers? servers,
  AppLinkScanner? scanner,
  bool initialRemember = true,
  DateTime? now,
}) {
  final activeBridge = bridge ?? connectBridge;
  if (!activeBridge.capabilities.supportsNearby) return Future<void>.value();
  return showSheet<void>(
    context,
    title: '附近服务器',
    width: 560,
    builder: (sheetContext) => NearbyConnectSheet(
      bridge: activeBridge,
      servers: servers,
      scanner: scanner,
      initialRemember: initialRemember,
      now: now,
      onConnect: (server, remember) {
        onConnect(server, remember);
        Navigator.of(sheetContext).maybePop();
      },
      onConnectWithProof: onConnectWithProof == null
          ? null
          : (server, remember, proof) {
              onConnectWithProof(server, remember, proof);
              Navigator.of(sheetContext).maybePop();
            },
      onClose: () => Navigator.of(sheetContext).maybePop(),
    ),
  );
}

enum _NearbyStage { candidates, inspecting, verify, mismatch, error, pairCode, pairing }

/// 「附近」候選清單、逐組核對指紋與通過釘選後的配對碼輸入內容。
class NearbyConnectSheet extends StatefulWidget {
  const NearbyConnectSheet({
    super.key,
    required this.bridge,
    required this.onConnect,
    this.onConnectWithProof,
    this.servers,
    this.scanner,
    this.initialRemember = true,
    this.now,
    this.onClose,
  });

  final ConnectBridge bridge;
  final OnConnect onConnect;

  /// 若呼叫端需將結果併入既有伺服器，透過此回呼一併取得本次核對的 [RouteBindingProof] 傳給 `Servers.add`。
  final void Function(Server server, bool remember, RouteBindingProof proof)? onConnectWithProof;
  final Servers? servers;
  final AppLinkScanner? scanner;

  /// 「记住此设备」預設值，使用者可在配對前自行關閉（不記住時憑據與路徑只留記憶體）。
  final bool initialRemember;

  final DateTime? now;
  final VoidCallback? onClose;

  @override
  State<NearbyConnectSheet> createState() => _NearbyConnectSheetState();
}

class _NearbyConnectSheetState extends State<NearbyConnectSheet> {
  StreamSubscription<List<NearbyCandidate>>? _browseSub;
  List<NearbyCandidate> _candidates = const [];
  var _browsing = true;
  String? _browseNotice;

  _NearbyStage _stage = _NearbyStage.candidates;
  NearbyCandidate? _selected;

  /// 單調遞增的驗證世代編號：任何取消、不一致、候選變更或重新開始都會遞增，
  /// 所有 await 回來後先比對世代編號，過時結果立即 abort 並丟棄，徹底阻絕競態。
  int _attemptGen = 0;

  /// 目前進行中或已驗證的候選識別鍵（選取當下記下，不依賴橋接回傳位址格式）。
  String? _activeCandidateKey;

  NearbyProbeResult? _probe;
  FingerprintCheckProgress? _progress;
  final Set<int> _reportedGroups = <int>{};
  var _busy = false;
  var _copied = false;
  Timer? _copiedTimer;

  String? _errorCode;
  String _errorMessage = '';

  /// 通過逐組核對或 QR 正式釘選握手後，保存以已驗證 SAN／位址建立的路由與授權證明。
  NearbyServerRoute? _verifiedRoute;
  RouteBindingProof? _bindingProof;
  String? _verifiedAddress;
  String? _expectedBackendId;
  String? _scannedCode;
  late var _remember = widget.initialRemember;
  final _shortCode = TextEditingController();
  final _token = SecretController()..masked = true;
  var _useToken = false;
  var _tokenBusy = false;
  var _tokenError = '';

  @override
  void initState() {
    super.initState();
    for (final ctrl in [_shortCode, _token]) {
      ctrl.addListener(() {
        if (mounted) setState(() {});
      });
    }
    _startBrowsing();
  }

  @override
  void dispose() {
    _attemptGen++;
    _copiedTimer?.cancel();
    _shortCode.dispose();
    _token.dispose();
    unawaited(_browseSub?.cancel());
    // 離開頁面時一律釋放當前探測資源（不論是否已驗證，遵守「不重用探測通道」原則）。
    final probeId = _probe?.probeId;
    _probe = null;
    if (probeId != null) {
      unawaited(widget.bridge.nearby.abort(probeId));
    }
    unawaited(widget.bridge.nearby.stop());
    super.dispose();
  }

  void _startBrowsing() {
    unawaited(_browseSub?.cancel());
    setState(() {
      _browsing = true;
      _errorCode = null;
      _errorMessage = '';
      if (_stage == _NearbyStage.error) _stage = _NearbyStage.candidates;
    });
    _browseSub = widget.bridge.nearby.browse().listen(
      _onCandidates,
      onError: (Object error, StackTrace _) {
        if (!mounted) return;
        _resetAttempt();
        final (code, message) = _describeError(error);
        setState(() {
          _browsing = false;
          _errorCode = code;
          _errorMessage = message;
          _stage = _NearbyStage.error;
        });
      },
    );
  }

  void _onCandidates(List<NearbyCandidate> next) {
    if (!mounted) return;
    // 候選變更檢查涵蓋全部活躍階段（inspecting / verify / pairCode / pairing），
    // 以開始探測當下記下的 identityKey 比對，候選消失或位址改變即遞增世代、abort 並清空進度。
    final activeKey = _activeCandidateKey;
    final inActiveFlow =
        _stage == _NearbyStage.inspecting ||
        _stage == _NearbyStage.verify ||
        _stage == _NearbyStage.pairCode ||
        _stage == _NearbyStage.pairing;
    if (inActiveFlow && activeKey != null) {
      final stillSame = next.any((item) => item.identityKey == activeKey);
      if (!stillSame) {
        if (_stage == _NearbyStage.pairing) {
          unawaited(widget.servers?.dropPairing());
        }
        _abortActiveAttempt(nextStage: _NearbyStage.candidates, notice: '候选设备信息已变化，核对进度已清除，请重新选择并核对。');
      }
    }
    setState(() {
      _candidates = next;
      _browsing = false;
      if (_selected != null && !next.any((item) => item.identityKey == _selected!.identityKey)) {
        _selected = null;
      }
    });
  }

  (String, String) _describeError(Object error) => switch (error) {
    ConnectBridgeException(:final code, :final message) => (code, message),
    _ => ('unknown', connectErrorMessage('unknown')),
  };

  /// 遞增世代並立即中止當前探測、清除全部暫存指紋、進度與已驗證路由。
  void _resetAttempt() {
    _attemptGen++;
    final probeId = _probe?.probeId;
    _probe = null;
    _progress = null;
    _activeCandidateKey = null;
    _reportedGroups.clear();
    _verifiedRoute = null;
    _bindingProof = null;
    _verifiedAddress = null;
    _expectedBackendId = null;
    _scannedCode = null;
    _tokenBusy = false;
    _tokenError = '';
    _token.clear();
    if (probeId != null) {
      unawaited(widget.bridge.nearby.abort(probeId));
    }
  }

  void _abortActiveAttempt({required _NearbyStage nextStage, String? notice}) {
    _resetAttempt();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _copied = false;
      _browseNotice = notice;
      _stage = nextStage;
    });
  }

  void _failCurrentAttempt(int gen, Object error) {
    if (!mounted || gen != _attemptGen) return;
    _resetAttempt();
    final (code, message) = _describeError(error);
    setState(() {
      _busy = false;
      _errorCode = code;
      _errorMessage = message;
      _stage = _NearbyStage.error;
    });
  }

  /// 選擇「逐组核对指纹」：只做無憑據連線探測，不傳送任何憑據或業務資料。
  Future<void> _beginManualVerify(NearbyCandidate candidate) async {
    if (_busy) return;
    _resetAttempt();
    final gen = _attemptGen;
    final candidateKey = candidate.identityKey;
    setState(() {
      _selected = candidate;
      _activeCandidateKey = candidateKey;
      _busy = true;
      _browseNotice = null;
      _errorCode = null;
      _errorMessage = '';
      _stage = _NearbyStage.inspecting;
    });
    try {
      final probe = await widget.bridge.nearby.inspect(candidate);
      if (!mounted || gen != _attemptGen) {
        // 已取消、切到其他候選或候選已變更：立即中止這筆過時探測並丟棄結果。
        unawaited(widget.bridge.nearby.abort(probe.probeId));
        return;
      }
      final progress = FingerprintCheckProgress.initial(
        probeId: probe.probeId,
        serviceId: probe.serviceId,
        candidateKey: candidateKey,
        spkiSha256: probe.spkiSha256,
      );
      setState(() {
        _probe = probe;
        _progress = progress;
        _reportedGroups.clear();
        _busy = false;
        _stage = _NearbyStage.verify;
      });
    } catch (error) {
      _failCurrentAttempt(gen, error);
    }
  }

  /// 選擇「扫描配对码」：先掃取並驗證第 8.4 節 schemaVersion=1 App link，核對路由與位址，
  /// 再以專用 `nearby.verifyPin` 完成正式釘選握手且檢查 `pinnedVerified == true` 後才進入配對。
  Future<void> _beginQrVerify(NearbyCandidate candidate) async {
    if (_busy) return;
    final scan = widget.scanner ?? appLinkScanner;
    if (scan == null) {
      setState(() {
        _errorCode = ConnectErrorCode.unsupported;
        _errorMessage = '此设备无法扫描二维码，请选择「逐组核对指纹」。';
        _stage = _NearbyStage.error;
      });
      return;
    }
    _resetAttempt();
    final gen = _attemptGen;
    final candidateKey = candidate.identityKey;
    setState(() {
      _selected = candidate;
      _activeCandidateKey = candidateKey;
      _browseNotice = null;
      _errorCode = null;
      _errorMessage = '';
    });
    final link = await scan(context);
    if (!mounted || gen != _attemptGen) return;
    if (link == null) {
      _activeCandidateKey = null;
      return;
    }
    final now = (widget.now ?? clock.now()).toUtc();
    if (link.isExpiredAt(now)) {
      _resetAttempt();
      setState(() {
        _errorCode = ConnectErrorCode.pairExpired;
        _errorMessage = connectErrorMessage(ConnectErrorCode.pairExpired);
        _stage = _NearbyStage.error;
      });
      return;
    }
    if (link.route != PairingAppLinkRoute.nearby || link.spkiSha256 == null) {
      _resetAttempt();
      setState(() {
        _errorCode = ConnectErrorCode.invalidRoute;
        _errorMessage = '请扫描附近连接的配对二维码';
        _stage = _NearbyStage.error;
      });
      return;
    }
    // 探測前先檢查明確衝突：埠號不同，或兩邊皆為 IP 字面值卻不相同時立即阻擋。
    // 若 QR 依第 8.4 節採用 `.local:port` 而候選回報 IP，留待 verifyPin 取得已驗 SAN 名稱後再比對集合。
    final bothIp = _isIpLiteral(link.host) && _isIpLiteral(candidate.host);
    if (link.port != candidate.port ||
        (bothIp && _normalizeAuthority(link.host, link.port) != _normalizeAuthority(candidate.host, candidate.port))) {
      _resetAttempt();
      setState(() {
        _errorCode = ConnectErrorCode.invalidRoute;
        _errorMessage = '二维码中的地址与所选设备不一致，请确认目标设备后重新扫描。';
        _stage = _NearbyStage.error;
      });
      return;
    }

    setState(() {
      _busy = true;
      _stage = _NearbyStage.inspecting;
    });
    try {
      final probe = await widget.bridge.nearby.inspect(candidate);
      if (!mounted || gen != _attemptGen) {
        unawaited(widget.bridge.nearby.abort(probe.probeId));
        return;
      }
      _probe = probe;
      if (probe.spkiSha256 != link.spkiSha256) {
        _resetAttempt();
        setState(() {
          _busy = false;
          _errorCode = ConnectErrorCode.pinMismatch;
          _errorMessage = connectErrorMessage(ConnectErrorCode.pinMismatch);
          _stage = _NearbyStage.error;
        });
        return;
      }
      // 呼叫正式釘選握手介面，強制檢查 pinnedVerified、routeHandle、origin 與已驗服務主機名。
      final verified = await widget.bridge.nearby.verifyPin(
        probeId: probe.probeId,
        expectedSpkiSha256: link.spkiSha256!,
      );
      if (!mounted || gen != _attemptGen) {
        unawaited(widget.bridge.nearby.abort(probe.probeId));
        return;
      }
      final verifiedHost = verified.verifiedServiceHost;
      final verifiedOrigin = _validHttpsOrigin(verified.origin);
      final routeHandle = verified.routeHandle;
      if (!verified.pinnedVerified ||
          verifiedHost == null ||
          verifiedHost.isEmpty ||
          verifiedOrigin == null ||
          routeHandle == null ||
          routeHandle.isEmpty) {
        _resetAttempt();
        setState(() {
          _busy = false;
          _errorCode = ConnectErrorCode.pinMismatch;
          _errorMessage = connectErrorMessage(ConnectErrorCode.pinMismatch);
          _stage = _NearbyStage.error;
        });
        return;
      }
      // 握手後核對 QR 的 authority 是否屬於已驗服務名稱（`.local:port`）或已驗位址（IP:port）。
      if (!_matchesVerifiedAuthority(
        link,
        verifiedHost: verifiedHost,
        verifiedOrigin: verifiedOrigin,
        verifiedAddress: verified.verifiedAddress,
      )) {
        unawaited(closeRoute(BridgeRoute(kind: BridgeRouteKind.nearby, handle: routeHandle, origin: verifiedOrigin)));
        _resetAttempt();
        setState(() {
          _busy = false;
          _errorCode = ConnectErrorCode.invalidRoute;
          _errorMessage = '二维码中的地址与所选设备不一致，请确认目标设备后重新扫描。';
          _stage = _NearbyStage.error;
        });
        return;
      }
      // 路由一律以正式釘選握手核對後的 SAN、origin 與原生核發句柄建立，絕不寫入 Server.address 或取未簽名廣播名。
      final route = NearbyServerRoute(
        serviceId: probe.serviceId,
        verifiedName: verifiedHost,
        spkiSha256: probe.spkiSha256,
        lastAddress: verifiedOrigin,
        routeHandle: routeHandle,
      );
      final proof = TrustedQrRouteProof(code: link.code, expectedBackendId: link.backendId);
      final transportRoute = transportRouteOf(route);
      final canPair = transportRoute != null && routeSupported(transportRoute);
      setState(() {
        _busy = false;
        _verifiedRoute = route;
        _bindingProof = proof;
        _verifiedAddress = verifiedOrigin;
        _expectedBackendId = link.backendId;
        _scannedCode = link.code;
        // 僅在傳輸橋接支援此核對句柄時才進入配對請求；否則停在已驗證頁，不退回直連。
        _stage = canPair ? _NearbyStage.pairing : _NearbyStage.pairCode;
      });
    } catch (error) {
      _failCurrentAttempt(gen, error);
    }
  }

  /// 點擊「本组一致」：嚴格依序確認 [FingerprintCheckProgress.nextConfirmIndex]（不可跳組），
  /// 第 1–7 組即時回報原生端，第 8 組留待按下「验证并配对」觸發正式釘選握手。
  Future<void> _confirmNextGroup() async {
    final progress = _progress;
    final probe = _probe;
    if (_busy || progress == null || probe == null || progress.allConfirmed || !progress.isViewingNextToConfirm) {
      return;
    }
    final gen = _attemptGen;
    final index = progress.nextConfirmIndex;
    final value = progress.nextConfirmValue;
    final nextProgress = progress.confirmNext();

    if (!nextProgress.allConfirmed && !_reportedGroups.contains(index)) {
      setState(() => _busy = true);
      try {
        await widget.bridge.nearby.confirmGroup(probeId: probe.probeId, groupIndex: index, groupValue: value);
        if (!mounted || gen != _attemptGen) {
          unawaited(widget.bridge.nearby.abort(probe.probeId));
          return;
        }
        _reportedGroups.add(index);
        setState(() {
          _progress = nextProgress;
          _busy = false;
        });
      } catch (error) {
        _failCurrentAttempt(gen, error);
      }
      return;
    }

    setState(() => _progress = nextProgress);
  }

  /// 點擊「不一致」：立即斷線、丟棄暫存指紋與進度，不保存驗證紀錄、不發配對請求、不改原有伺服器紀錄。
  void _rejectMismatch() {
    _abortActiveAttempt(nextStage: _NearbyStage.mismatch);
  }

  /// 點擊「取消」：立即中止進行中探測、丟棄暫存指紋與進度並返回候選清單。
  void _cancelVerify() {
    _abortActiveAttempt(nextStage: _NearbyStage.candidates);
  }

  /// 複製完整指紋：僅複製八組指紋純文字，絕不推進任何一組確認進度。
  Future<void> _copyFingerprint() async {
    final progress = _progress;
    if (progress == null) return;
    try {
      await Clipboard.setData(ClipboardData(text: formatFingerprintForCopy(progress.groups)));
    } catch (_) {
      // 無剪貼簿環境忽略錯誤，同樣不改變任何核對進度。
    }
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  /// 8 組皆依序確認後按下「验证并配对」：先送出第 8 組確認（中間步驟不給句柄），
  /// 再執行最後一次正式釘選握手 `verifyPin` 取得 `{routeHandle, origin}`，通過後才進入配對碼輸入。
  Future<void> _verifyAndProceedToPairing() async {
    final progress = _progress;
    final probe = _probe;
    if (_busy || progress == null || probe == null || !progress.allConfirmed) return;
    final gen = _attemptGen;
    setState(() => _busy = true);
    try {
      NearbyGroupConfirmation? lastResult;
      for (var i = 0; i < fingerprintGroupCount; i++) {
        if (_reportedGroups.contains(i)) continue;
        lastResult = await widget.bridge.nearby.confirmGroup(
          probeId: probe.probeId,
          groupIndex: i,
          groupValue: progress.groups[i],
        );
        if (!mounted || gen != _attemptGen) {
          unawaited(widget.bridge.nearby.abort(probe.probeId));
          return;
        }
        _reportedGroups.add(i);
      }
      if (lastResult == null || !lastResult.allConfirmed) {
        throw ConnectBridgeException(ConnectErrorCode.pinMismatch);
      }
      // 句柄與 origin 僅來自最後一次正式釘選握手結果，不從中間組別確認取得。
      final verified = await widget.bridge.nearby.verifyPin(
        probeId: probe.probeId,
        expectedSpkiSha256: probe.spkiSha256,
      );
      if (!mounted || gen != _attemptGen) {
        unawaited(widget.bridge.nearby.abort(probe.probeId));
        return;
      }
      final verifiedHost = verified.verifiedServiceHost;
      final verifiedOrigin = _validHttpsOrigin(verified.origin);
      final routeHandle = verified.routeHandle;
      if (!verified.pinnedVerified ||
          verifiedHost == null ||
          verifiedHost.isEmpty ||
          verifiedOrigin == null ||
          routeHandle == null ||
          routeHandle.isEmpty) {
        throw ConnectBridgeException(ConnectErrorCode.pinMismatch);
      }
      // 路由一律以正式釘選握手核對過的 SAN、origin 與句柄建立，絕不寫入 Server.address 或取 _selected。
      final route = NearbyServerRoute(
        serviceId: probe.serviceId,
        verifiedName: verifiedHost,
        spkiSha256: probe.spkiSha256,
        lastAddress: verifiedOrigin,
        routeHandle: routeHandle,
      );
      final proof = ManualVerifyRouteProof(probeId: probe.probeId, spkiSha256: probe.spkiSha256);
      setState(() {
        _busy = false;
        _verifiedRoute = route;
        _bindingProof = proof;
        _verifiedAddress = verifiedOrigin;
        _expectedBackendId = null;
        _scannedCode = null;
        _shortCode.clear();
        _token.clear();
        _useToken = false;
        _tokenError = '';
        _stage = _NearbyStage.pairCode;
      });
    } catch (error) {
      _failCurrentAttempt(gen, error);
    }
  }

  bool get _hasSupportedTransport {
    final route = _verifiedRoute;
    if (route == null) return false;
    final transportRoute = transportRouteOf(route);
    return transportRoute is BridgeRoute && routeSupported(transportRoute);
  }

  void _startManualPairing() {
    if (!_hasSupportedTransport) return;
    if (_scannedCode == null && cleanCode(_shortCode.text).length != 8) return;
    setState(() => _stage = _NearbyStage.pairing);
  }

  Future<void> _submitTokenAuth() async {
    if (_tokenBusy || !_hasSupportedTransport) return;
    final route = _verifiedRoute;
    final address = _verifiedAddress;
    if (route == null || address == null) return;
    final token = cleanToken(_token.text);
    if (token == null) {
      setState(() => _tokenError = '访问令牌格式有误');
      return;
    }
    final bridgeRoute = transportRouteOf(route);
    if (bridgeRoute is! BridgeRoute || bridgeRoute.handle.isEmpty || !routeSupported(bridgeRoute)) {
      setState(() => _tokenError = '附近连接需要先完成指纹核对');
      return;
    }
    final gen = _attemptGen;
    final phone = MediaQuery.sizeOf(context).shortestSide < 600;
    setState(() {
      _tokenBusy = true;
      _tokenError = '';
    });
    try {
      final transport = transportFor(address, bridgeRoute);
      final api = (debugPairApi ?? (addr, tok, tr) => Api(addr, tok, '/api/v1', tr))(address, token, transport);
      final info = await Info.read(api);
      if (!mounted || gen != _attemptGen) return;
      if (info.backendId.isEmpty) throw const FormatException('此执行内核的协议版本不兼容');
      final expectedId = _expectedBackendId;
      if (expectedId != null && expectedId.isNotEmpty && info.backendId != expectedId) {
        throw const FormatException('服务器身份与核对信息不一致，已停止连接。');
      }
      final compat = assessServerCompat(
        compat: info.compat,
        protocolVersion: info.protocolVersion,
        coreVersion: info.version,
        isWeb: isWebApp,
      );
      if (compat.isBlocked) {
        final ownCh = ownClientChannel(version: ownClientVersion);
        throw FormatException(compat.describe(clientVersion: ownClientVersion, clientChannel: ownCh));
      }
      final device = _remember && info.capabilities['devices'] == true
          ? await registerDevice(api, deviceName(phone: phone))
          : null;
      if (!mounted || gen != _attemptGen) return;
      setState(() => _tokenBusy = false);
      _handleConnected(
        Server(
          id: info.backendId,
          name: info.label.isEmpty ? route.verifiedName : info.label,
          address: '',
          token: device?.token ?? token,
          device: device?.device ?? '',
          routes: [route],
          activeRouteKey: route.key,
        ),
      );
    } catch (error) {
      if (!mounted || gen != _attemptGen) return;
      setState(() {
        _tokenBusy = false;
        _tokenError = switch (error) {
          TransportUnsupported(:final message) => message,
          TransportError(:final message) => message,
          _ => describeConnectError(error),
        };
      });
    }
  }

  void _handleConnected(Server server) {
    final route = _verifiedRoute;
    final proof = _bindingProof;
    final next = route != null ? server.copyWith(routes: [route], activeRouteKey: route.key) : server;
    // 釋放無憑據探測會話；契約規定 abort 不影響已由 verifyPin 核發的 routeHandle。
    final probeId = _probe?.probeId;
    _probe = null;
    if (probeId != null) {
      unawaited(widget.bridge.nearby.abort(probeId));
    }
    if (proof != null && widget.onConnectWithProof != null) {
      widget.onConnectWithProof!(next, _remember, proof);
      return;
    }
    widget.onConnect(next, _remember);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final body = switch (_stage) {
      _NearbyStage.candidates => _buildCandidates(c, k),
      _NearbyStage.inspecting => _buildInspecting(c, k),
      _NearbyStage.verify => _buildVerify(c, k),
      _NearbyStage.mismatch => _buildMismatch(c, k),
      _NearbyStage.error => _buildError(c, k),
      _NearbyStage.pairCode => _buildPairCode(c, k),
      _NearbyStage.pairing => _buildPairing(c, k),
    };
    return DocScroll(top: 14, children: [body]);
  }

  Widget _buildCandidates(TapColors c, double k) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 14 * k,
    children: [
      Text(
        '仅在打开此页面时搜索局域网内已开启「附近连接」的服务器。广播信息未经签名，连接前须验证服务器身份。',
        style: TapText.sans(12.0714, height: 19.3143, color: c.mutedFg),
      ),
      if (_browseNotice != null) _NoticeBanner(text: _browseNotice!, icon: TapIcon.info, color: c.mutedFg, k: k),
      if (_browsing && _candidates.isEmpty)
        _CardBox(
          k: k,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 8 * k,
            children: [
              Spinner(size: 16 * k, color: c.mutedFg),
              Text('正在搜索附近服务器…', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
            ],
          ),
        )
      else if (_candidates.isEmpty)
        _CardBox(
          k: k,
          child: Column(
            spacing: 8 * k,
            children: [
              TapIconView(TapIcon.server, size: 24 * k, color: c.mutedFg),
              Text(
                '未发现附近的服务器',
                style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
              ),
              Text(
                '请确认目标设备与当前设备处于同一局域网，且已在目标服务器上开启「附近连接」。',
                textAlign: TextAlign.center,
                style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
              ),
              SizedBox(height: 4 * k),
              TouchHitPad(
                minWidth: 38,
                minHeight: 38,
                child: TapButton(label: '重新搜索', icon: TapIcon.refreshCw, small: true, onPressed: _startBrowsing),
              ),
            ],
          ),
        )
      else
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [for (final candidate in _candidates) _buildCandidateCard(c, k, candidate)],
        ),
    ],
  );

  Widget _buildCandidateCard(TapColors c, double k, NearbyCandidate candidate) {
    final selected = _selected?.identityKey == candidate.identityKey;
    void toggle() => setState(() => _selected = selected ? null : candidate);
    return FocusTap(
      onTap: toggle,
      radius: TapSizes.radiusLg * k,
      unit: k,
      child: Semantics(
        container: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: toggle,
          child: AnimatedContainer(
            duration: TapMotion.fast,
            padding: EdgeInsets.all(14 * k),
            decoration: BoxDecoration(
              color: selected ? c.brandSoft : c.panelBg,
              border: Border.all(color: selected ? c.brand : c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10 * k,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 10 * k,
                  children: [
                    Padding(
                      padding: EdgeInsets.only(top: 2 * k),
                      child: TapIconView(TapIcon.server, size: 18 * k, color: selected ? c.brand : c.mutedFg),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 3 * k,
                        children: [
                          Text(
                            candidate.instanceName,
                            style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
                          ),
                          Text(candidate.authority, style: TapText.mono(11.1429, height: 16.7143, color: c.mutedFg)),
                        ],
                      ),
                    ),
                    _StatusBadge(label: '待验证', k: k),
                  ],
                ),
                if (selected) ...[
                  Container(height: k, color: c.border),
                  Text('请选择一种方式验证此主机的身份：', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
                  Wrap(
                    spacing: 8 * k,
                    runSpacing: 8 * k,
                    children: [
                      TapButton(
                        label: '扫描配对码',
                        icon: TapIcon.qrCode,
                        primary: true,
                        onPressed: () => _beginQrVerify(candidate),
                      ),
                      TapButton(
                        label: '逐组核对指纹',
                        icon: TapIcon.shieldCheck,
                        onPressed: () => _beginManualVerify(candidate),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInspecting(TapColors c, double k) => _CardBox(
    k: k,
    child: Column(
      spacing: 10 * k,
      children: [
        Spinner(size: 20 * k, color: c.brand),
        Text(
          '正在获取服务器指纹…',
          style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
        ),
        if (_selected case final candidate?)
          Text('${candidate.instanceName} · ${candidate.authority}', style: TapText.mono(11.1429, color: c.mutedFg)),
        Text(
          '当前仅进行无凭据连接探测，不会发送访问凭据或配对码。',
          textAlign: TextAlign.center,
          style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
        ),
        TouchHitPad(
          minWidth: 38,
          minHeight: 38,
          child: TapTextButton(label: '取消', onPressed: _cancelVerify),
        ),
      ],
    ),
  );

  Widget _buildVerify(TapColors c, double k) {
    final probe = _probe!;
    final progress = _progress!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14 * k,
      children: [
        // 候選主機標頭與演算法（明確標記「待验证」，不當成可信來源）
        _CardBox(
          k: k,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 6 * k,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      probe.instanceName,
                      style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
                    ),
                  ),
                  _StatusBadge(label: '待验证', k: k),
                ],
              ),
              Text(
                '${probe.address} · ${probe.algorithm}',
                style: TapText.mono(11.1429, height: 16.7143, color: c.mutedFg),
              ),
            ],
          ),
        ),

        // 第 4 節原文安全提示
        _NoticeBanner(text: nearbyManualVerifyNotice, icon: TapIcon.shieldQuestion, color: c.fg, k: k),

        // 進度列與 8 組等寬指紋（窄螢幕只在組間換行，不截斷中段）
        Row(
          children: [
            Expanded(
              child: Text(
                progress.nextConfirmLabel,
                style: TapText.sans(
                  12.5357,
                  height: 18.8036,
                  weight: FontWeight.w600,
                  color: progress.allConfirmed ? c.success : c.fg,
                ),
              ),
            ),
            Text(
              '已确认 ${progress.confirmedCount} / $fingerprintGroupCount',
              style: TapText.mono(
                11.1429,
                height: 16.7143,
                color: c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ],
        ),

        // 八組指紋：每組為不可拆開的整體，確保窄螢幕只在組間換行；點擊僅切換檢視焦點，不可跳組確認。
        FingerprintGroupGrid(
          tile: (i) => FingerprintGroupTile(
            index: i,
            value: progress.groups[i],
            focused: !progress.allConfirmed && progress.focusedIndex == i,
            confirmed: progress.confirmed[i],
            status: progress.confirmed[i]
                ? '已确认'
                : !progress.allConfirmed && progress.nextConfirmIndex == i
                ? '当前核对'
                : '待核对',
            onTap: () => setState(() => _progress = progress.focus(i)),
          ),
        ),

        // 複製完整指紋（只複製八組指紋，不推進確認進度）
        Align(
          alignment: Alignment.centerLeft,
          child: TouchHitPad(
            minWidth: 38,
            minHeight: 38,
            child: TapTextButton(
              label: _copied ? '已复制完整指纹' : '复制完整指纹',
              icon: _copied ? TapIcon.check : TapIcon.copy,
              onPressed: _copyFingerprint,
            ),
          ),
        ),

        // 順序核對卡片（嚴格鎖定下一個待確認組，不預勾、無全部確認按鈕、不可跳組確認）
        if (!progress.allConfirmed)
          Container(
            padding: EdgeInsets.all(14 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.brand, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10 * k,
              children: [
                Row(
                  children: [
                    Text(
                      progress.nextConfirmLabel,
                      style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w600, color: c.brand),
                    ),
                    const Spacer(),
                    Text(
                      progress.nextConfirmValue,
                      style: TapText.mono(
                        12.5357,
                        height: 18.8036,
                        weight: FontWeight.w600,
                        color: c.fg,
                      ).copyWith(letterSpacing: 1.0, fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ],
                ),
                if (!progress.isViewingNextToConfirm)
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '请按顺序核对第 ${progress.nextConfirmIndex + 1} 组',
                          style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                        ),
                      ),
                      TouchHitPad(
                        minWidth: 38,
                        minHeight: 38,
                        child: TapTextButton(
                          label: '回到第 ${progress.nextConfirmIndex + 1} 组',
                          onPressed: () => setState(() => _progress = progress.focus(progress.nextConfirmIndex)),
                        ),
                      ),
                    ],
                  ),
                Row(
                  spacing: 10 * k,
                  children: [
                    Expanded(
                      child: TapButton(
                        label: '不一致',
                        icon: TapIcon.circleX,
                        quietDanger: true,
                        block: true,
                        onPressed: _busy ? null : _rejectMismatch,
                      ),
                    ),
                    Expanded(
                      child: TapButton(
                        label: '本组一致',
                        icon: TapIcon.check,
                        primary: true,
                        block: true,
                        busy: _busy,
                        onPressed: !_busy && progress.isViewingNextToConfirm ? _confirmNextGroup : null,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

        // 底部主操作：「验证并配对」（僅 8 組全部確認後才以主色高亮，避免未完成前與「本组一致」雙主色堆疊）
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            TapButton(
              label: _busy && progress.allConfirmed ? '正在验证连接…' : '验证并配对',
              icon: TapIcon.shieldCheck,
              primary: progress.allConfirmed,
              block: true,
              busy: _busy && progress.allConfirmed,
              onPressed: progress.allConfirmed && !_busy ? _verifyAndProceedToPairing : null,
            ),
            TapButton(label: '取消', block: true, onPressed: _busy ? null : _cancelVerify),
          ],
        ),
      ],
    );
  }

  Widget _buildMismatch(TapColors c, double k) => _CardBox(
    k: k,
    borderColor: mix(c.destructive, 0.32, _transparent),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12 * k,
      children: [
        Row(
          spacing: 8 * k,
          children: [
            TapIconView(TapIcon.shieldOff, size: 20 * k, color: c.destructive),
            Expanded(
              child: Text(
                '指纹不一致，已停止连接',
                style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.destructive),
              ),
            ),
          ],
        ),
        Text(
          '已断开探测连接并清除暂存指纹与核对进度。未保存此设备的验证记录，也未发送配对请求。请确认目标设备正确，或从可信设备重新核对指纹与二维码。',
          style: TapText.sans(12.0714, height: 19.3143, color: c.fg),
        ),
        SizedBox(height: 2 * k),
        Row(
          spacing: 10 * k,
          children: [
            Expanded(
              child: TapButton(
                label: '返回附近列表',
                block: true,
                onPressed: () => setState(() {
                  _browseNotice = null;
                  _stage = _NearbyStage.candidates;
                }),
              ),
            ),
            if (_selected case final candidate?)
              Expanded(
                child: TapButton(
                  label: '扫描配对码',
                  icon: TapIcon.qrCode,
                  primary: true,
                  block: true,
                  onPressed: () => _beginQrVerify(candidate),
                ),
              ),
          ],
        ),
      ],
    ),
  );

  Widget _buildError(TapColors c, double k) => _CardBox(
    k: k,
    borderColor: mix(c.destructive, 0.32, _transparent),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12 * k,
      children: [
        Row(
          spacing: 8 * k,
          children: [
            TapIconView(
              _errorCode == ConnectErrorCode.localNetworkDenied ? TapIcon.wifiOff : TapIcon.triangleAlert,
              size: 20 * k,
              color: c.destructive,
            ),
            Expanded(
              child: Text(
                _errorCode == ConnectErrorCode.localNetworkDenied ? '无法访问本地网络' : '无法继续连接',
                style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.destructive),
              ),
            ),
          ],
        ),
        FormError(_errorMessage),
        Row(
          spacing: 10 * k,
          children: [
            Expanded(
              child: TapButton(
                label: _errorCode == ConnectErrorCode.localNetworkDenied ? '重新搜索' : '返回附近列表',
                primary: true,
                block: true,
                onPressed: _startBrowsing,
              ),
            ),
            if (widget.onClose != null)
              Expanded(
                child: TapButton(label: '关闭', block: true, onPressed: widget.onClose),
              ),
          ],
        ),
      ],
    ),
  );

  Widget _buildPairCode(TapColors c, double k) {
    final route = _verifiedRoute!;
    final hasPinnedTransport = _hasSupportedTransport;
    final pairReady = hasPinnedTransport && (_scannedCode != null || cleanCode(_shortCode.text).length == 8);
    final tokenReady = hasPinnedTransport && _token.text.trim().isNotEmpty && !_tokenBusy;
    final displayAddr = (route.lastAddress ?? _verifiedAddress ?? '').replaceFirst(RegExp(r'^https?://'), '');
    final shownToken = !_token.masked;
    void toggleTokenEye() => _token.masked = !_token.masked;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14 * k,
      children: [
        _CardBox(
          k: k,
          borderColor: mix(c.success, 0.35, _transparent),
          child: Row(
            spacing: 8 * k,
            children: [
              TapIconView(TapIcon.shieldCheck, size: 18 * k, color: c.success),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2 * k,
                  children: [
                    Text(
                      '已验证服务器指纹',
                      style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.success),
                    ),
                    Text('${route.verifiedName} · $displayAddr', style: TapText.mono(11.1429, color: c.mutedFg)),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (!hasPinnedTransport)
          _NoticeBanner(text: '当前设备暂不支持绑定指纹的附近传输通道，无法发送配对请求。', icon: TapIcon.info, color: c.mutedFg, k: k)
        else ...[
          if (_scannedCode == null)
            SettingsSeg<bool>(
              label: '附近验证方式',
              value: _useToken,
              stretch: true,
              options: const [(false, '配对码'), (true, '访问令牌')],
              onChanged: _tokenBusy
                  ? null
                  : (next) => setState(() {
                      _useToken = next;
                      _tokenError = '';
                    }),
            ),
          if (_scannedCode == null && _useToken) ...[
            Text(
              '请输入在目标服务器生成的访问令牌（例如执行 tap-code token create 生成），凭据将沿已绑定指纹的安全通道验证。',
              style: TapText.sans(12.0714, height: 19.3143, color: c.mutedFg),
            ),
            Stack(
              children: [
                LabeledField(
                  label: '访问令牌',
                  controller: _token,
                  placeholder: '粘贴执行内核生成的访问令牌',
                  mono: true,
                  onSubmitted: (_) => _submitTokenAuth(),
                ),
                Positioned(
                  right: 4 * k,
                  bottom: 3 * k,
                  width: 32 * k,
                  height: 32 * k,
                  child: TouchHitPad(
                    minWidth: 38,
                    minHeight: 38,
                    child: FocusTap(
                      onTap: toggleTokenEye,
                      radius: TapSizes.radiusSm * k,
                      unit: k,
                      child: Semantics(
                        container: true,
                        button: true,
                        label: shownToken ? '隐藏访问令牌' : '显示访问令牌',
                        excludeSemantics: true,
                        onTap: toggleTokenEye,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: toggleTokenEye,
                            child: ColoredBox(
                              color: c.bg,
                              child: Center(
                                child: TapIconView(
                                  shownToken ? TapIcon.eyeOff : TapIcon.eye,
                                  size: 15 * k,
                                  color: c.mutedFg,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (_tokenError.isNotEmpty) FormError(_tokenError),
          ] else if (_scannedCode == null) ...[
            Text(
              '请在已登录的可信设备上打开「设置 → 访问与连接 → 设备与访问令牌」，输入二维码旁边的 8 位配对码完成授权。',
              style: TapText.sans(12.0714, height: 19.3143, color: c.mutedFg),
            ),
            PairingCodeBoxes(label: '配对码', controller: _shortCode, onSubmitted: (_) => _startManualPairing()),
          ],
          CheckRow(
            value: _remember,
            onChanged: (value) => setState(() => _remember = value),
            title: '记住此设备',
            note: rememberNote(),
          ),
          if (_scannedCode == null && _useToken)
            TapButton(
              label: _tokenBusy ? '正在连接…' : '连接',
              icon: TapIcon.arrowRight,
              primary: true,
              block: true,
              busy: _tokenBusy,
              onPressed: tokenReady ? _submitTokenAuth : null,
            )
          else
            TapButton(
              label: '配对',
              icon: TapIcon.arrowRight,
              primary: true,
              block: true,
              onPressed: pairReady ? _startManualPairing : null,
            ),
        ],
        TapButton(
          label: '取消',
          block: true,
          onPressed: _tokenBusy ? null : () => _abortActiveAttempt(nextStage: _NearbyStage.candidates),
        ),
      ],
    );
  }

  Widget _buildPairing(TapColors c, double k) {
    final route = _verifiedRoute!;
    final address = _verifiedAddress!;
    final code = _scannedCode ?? cleanCode(_shortCode.text);
    final phone = MediaQuery.sizeOf(context).shortestSide < 600;
    return PairPhone(
      key: ValueKey('nearby:${route.key}:${route.spkiSha256}:${route.routeHandle}:$code'),
      address: address,
      code: code,
      phone: phone,
      bare: true,
      cancelLabel: '返回附近列表',
      servers: _remember ? widget.servers : null,
      routeType: 'nearby',
      routeKey: route.key,
      spkiSha256: route.spkiSha256,
      routeHandle: route.routeHandle,
      verifiedName: route.verifiedName,
      expectedBackendId: _expectedBackendId,
      transportRoute: transportRouteOf(route),
      onConnect: _handleConnected,
      onCancel: () => _abortActiveAttempt(nextStage: _NearbyStage.candidates),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.label, required this.k});

  final String label;
  final double k;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 2 * k),
      decoration: BoxDecoration(
        color: c.muted,
        border: Border.all(color: c.borderStrong, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Text(
        label,
        style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg),
      ),
    );
  }
}

class _NoticeBanner extends StatelessWidget {
  const _NoticeBanner({required this.text, required this.icon, required this.color, required this.k});

  final String text;
  final TapIcon icon;
  final Color color;
  final double k;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
      decoration: BoxDecoration(
        color: c.muted,
        border: Border.all(color: c.borderStrong, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: TapIconView(icon, size: 16 * k, color: color),
          ),
          Expanded(
            child: Text(text, style: TapText.sans(11.6071, height: 17.9911, color: color)),
          ),
        ],
      ),
    );
  }
}

class _CardBox extends StatelessWidget {
  const _CardBox({required this.child, required this.k, this.borderColor});

  final Widget child;
  final double k;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: borderColor ?? c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: child,
    );
  }
}
