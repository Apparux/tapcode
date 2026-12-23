// 共享文件夹与远程执行授权中的「连接远程执行内核」组件：
// - 主入口 [PoolOutboundConnect]：由本机主动连接远程执行内核（POST /servers，支持此设备已保存的直连服务器一键桥接、
//   访问令牌与 8 位配对码／扫码）并建立反向同步通道，无需开放本机入站端口，也无需在远程内核添加本机。
// - 桥接工具 [bridgeDirectServerToLocalRelay]：当用户已在当前客户端保存远程直连服务器（Servers.list）时，利用该连接开出一次性配对、
//   由本机内核主动认领并经 4 位校验码核对后自动批准，免去重新输入网址与令牌。
// - 兼容入口 [PoolPeerInvite]：仅在「兼容旧版：由对方内核主动连接本机」折叠区内提供旧式 B -> A 被动连接（生成配对码／新建访问凭据）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/access_token.dart';
import '../../logic/pair_link.dart';
import '../../logic/pool.dart';
import '../../logic/servers.dart';
import '../../state/servers.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/pairing_code_boxes.dart';
import '../../ui/form.dart' show Disclosure, cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/secret_eye.dart' show SecretController;
import '../../ui/ui_scale.dart';
import '../qr_scan.dart';
import 'device_page.dart' show AccessFor, CopyBox, CreateTokenForm, PairDevice;
import 'parts.dart';
import 'server_settings.dart' show InlineActions;
import 'settings.dart';
import 'tailscale_picker.dart';

/// 等對方登記時多久重讀一次、最多讀幾次（3 秒 × 60 次，約 3 分鐘）。
const poolInvitePoll = Duration(seconds: 3);
const poolInvitePollTimes = 60;

String normalizePoolServerUrl(String raw) {
  var s = raw.trim().toLowerCase();
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/// 將此設備已保存的直連伺服器（`Servers.list`）橋接為本機執行內核的主動外連目標（`POST /servers`）：
/// 1. 若本機 `/servers` 已有同一 `backendId` 或網址且未失效的記錄，直接沿用；
/// 2. 否則透過當前設備在目標伺服器的已授權憑據建立一次性配對（`POST /pairings`），由本機內核主動認領（`POST /servers`），
///    核對雙方 4 位校驗碼一致後自動批准（`POST /pairings/{id}/approve`），等待本機內核領取專屬裝置憑據並建立反向同步通道。
Future<RemoteServer> bridgeDirectServerToLocalRelay({
  required Api localApi,
  required Server direct,
  Workspace? workspace,
  Api Function(Server direct)? directApiBuilder,
  Duration pollInterval = const Duration(milliseconds: 250),
  int maxPolls = 36,
}) async {
  final targetAddr = direct.address.trim();
  if (targetAddr.isEmpty) {
    throw FormatException('「${direct.name}」未保存可直连的网址，请在下方手动填写远程内核网址');
  }
  final normTarget = normalizePoolServerUrl(targetAddr);
  String? reconnectId;
  try {
    final rawList = await localApi.get<List<dynamic>>('/servers');
    for (final item in rawList) {
      if (item is! Map || item['state'] == 'pairing') continue;
      final srv = RemoteServer.fromJson(item.cast<String, dynamic>());
      final sameBackend = srv.backendId != null && srv.backendId!.isNotEmpty && srv.backendId == direct.id;
      final sameUrl = srv.url.trim().isNotEmpty && normalizePoolServerUrl(srv.url) == normTarget;
      if (sameBackend || sameUrl) {
        if (srv.state == 'unauthorized') {
          reconnectId = srv.id;
          break;
        }
        return srv;
      }
    }
  } catch (_) {}

  final directApi = (directApiBuilder ?? (s) => Api(s.connectAddress, s.token))(direct);
  Map<String, dynamic> opened;
  try {
    opened = await directApi.post<Map<String, dynamic>>('/pairings', const {'by': 'Tap Code 客户端'});
  } on ApiError catch (err) {
    if (err.status == 401 || err.status == 403) {
      throw FormatException('当前设备在「${direct.name}」的登录已失效，请在下方填写该远程内核的访问令牌或配对码');
    }
    rethrow;
  }
  final pairingId = (opened['id'] as String?) ?? '';
  final code = (opened['code'] as String?) ?? '';
  if (pairingId.isEmpty || code.isEmpty) {
    throw const FormatException('远程内核返回的配对信息不完整');
  }

  String? srvId;
  try {
    final started = reconnectId != null
        ? await localApi.post<Map<String, dynamic>>('/servers/${Uri.encodeComponent(reconnectId)}/reconnect', {
            'code': code,
          })
        : await localApi.post<Map<String, dynamic>>('/servers', {'url': targetAddr, 'code': code});
    if (started['pairing'] == null) {
      final connected = RemoteServer.fromJson(started);
      if (workspace != null) unawaited(workspace.reloadServers());
      return connected;
    }
    srvId = started['id'] as String?;
    final expectedCheck = started['pairing'] is Map ? (started['pairing'] as Map)['check'] as String? : null;
    final status = await directApi.get<Map<String, dynamic>>('/pairings/${Uri.encodeComponent(pairingId)}');
    final claim = status['claim'] is Map ? (status['claim'] as Map).cast<String, dynamic>() : null;
    final actualCheck = claim?['check'] as String?;
    if (status['state'] != 'claimed' ||
        expectedCheck == null ||
        expectedCheck.isEmpty ||
        actualCheck != expectedCheck) {
      await directApi
          .post<Object?>('/pairings/${Uri.encodeComponent(pairingId)}/reject', const {})
          .catchError((_) => null);
      if (srvId != null) {
        await localApi.delete<Object?>('/servers/${Uri.encodeComponent(srvId)}/pairing').catchError((_) => null);
      }
      throw const FormatException('远程内核配对校验码不一致，已中止连接');
    }
    final claimName = (claim?['name'] as String?)?.trim();
    await directApi.post<Object?>('/pairings/${Uri.encodeComponent(pairingId)}/approve', {
      'name': (claimName != null && claimName.isNotEmpty) ? claimName : 'Tap Code 本机内核',
    });

    for (var i = 0; i < maxPolls; i++) {
      if (i > 0) await Future<void>.delayed(pollInterval);
      final curJson = await localApi.get<Map<String, dynamic>>('/servers/${Uri.encodeComponent(srvId!)}');
      final cur = RemoteServer.fromJson(curJson);
      if (cur.pairing == null) {
        if (workspace != null) unawaited(workspace.reloadServers());
        return cur;
      }
      if (cur.pairing?.error case final err? when err.isNotEmpty) {
        throw FormatException(err);
      }
    }
    throw const FormatException('等待本机执行内核领取远程凭据超时，请重试');
  } catch (_) {
    await directApi.delete<Object?>('/pairings/${Uri.encodeComponent(pairingId)}').catchError((_) => null);
    if (srvId != null) {
      await localApi.delete<Object?>('/servers/${Uri.encodeComponent(srvId)}/pairing').catchError((_) => null);
    }
    rethrow;
  }
}

/// 主导端外连远程执行内核表单（`A -> B`）：通过本机 `POST /servers` 主动连接远程内核，连接完成后刷新可选授权列表。
class PoolOutboundConnect extends StatefulWidget {
  const PoolOutboundConnect({
    super.key,
    required this.title,
    required this.onConnected,
    required this.nextStep,
    this.note,
    this.boxed = true,
    this.api,
    this.workspace,
    this.existingUrls = const {},
    this.existingBackendIds = const {},
    this.showSavedDirectServers = true,
    this.directApiBuilder,
    this.showLegacyFold = false,
    this.legacyExtra,
    this.legacyPeers = const [],
    this.onLegacyRefresh,
    this.legacyNextStep,
  });

  final String title;
  final FutureOr<void> Function(RemoteServer server) onConnected;
  final String nextStep;
  final String? note;
  final bool boxed;
  final Api? api;
  final Workspace? workspace;
  final Set<String> existingUrls;
  final Set<String> existingBackendIds;
  final bool showSavedDirectServers;
  final Api Function(Server direct)? directApiBuilder;

  /// 是否在底部收纳旧式 `B -> A` 被动连接折叠区（默认收起）。
  final bool showLegacyFold;
  final Widget? legacyExtra;
  final List<PoolPeer> legacyPeers;
  final Future<void> Function()? onLegacyRefresh;
  final String? legacyNextStep;

  @override
  State<PoolOutboundConnect> createState() => _PoolOutboundConnectState();
}

class _PoolOutboundConnectState extends State<PoolOutboundConnect> {
  final _url = TextEditingController();
  final _urlFocus = FocusNode();
  final _token = SecretController()..masked = true;
  final _code = TextEditingController();
  final _codeFocus = FocusNode();
  final _tailscale = TailscalePickerController();

  String _authTab = 'token';
  bool get _byCode => _authTab != 'token';
  var _busy = false;
  String? _bridgingDirectId;
  String? _error;
  String? _scannedLongCode;
  String? _connectedName;
  var _legacyOpen = false;

  ({String id, ServerPairing pairing})? _pairingStarted;
  RemoteServer? _pairingCurrent;
  String? _pairingStatusError;
  Timer? _pairingPoll;
  ServerSpace? _watchedSpace;

  @override
  void initState() {
    super.initState();
    for (final field in <Listenable>[_url, _token, _code]) {
      field.addListener(_onFieldChanged);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = SettingsScope.maybeOf(context);
    final nextSpace = widget.workspace?.hostSpace ?? controller?.local;
    if (!identical(_watchedSpace, nextSpace)) {
      _watchedSpace?.removeListener(_onSpaceChanged);
      _watchedSpace?.remoteSnapshots.removeListener(_syncFromPush);
      _watchedSpace = nextSpace;
      _watchedSpace?.addListener(_onSpaceChanged);
      _watchedSpace?.remoteSnapshots.addListener(_syncFromPush);
    }
  }

  @override
  void dispose() {
    _pairingPoll?.cancel();
    _watchedSpace?.removeListener(_onSpaceChanged);
    _watchedSpace?.remoteSnapshots.removeListener(_syncFromPush);
    for (final field in <Listenable>[_url, _token, _code]) {
      field.removeListener(_onFieldChanged);
    }
    _url.dispose();
    _urlFocus.dispose();
    _token.dispose();
    _code.dispose();
    _codeFocus.dispose();
    _tailscale.dispose();
    super.dispose();
  }

  void _onFieldChanged() {
    if (!mounted) return;
    setState(() {
      if (_error != null) _error = null;
    });
  }

  Workspace? _resolveWorkspace(SettingsController? controller) => widget.workspace ?? controller?.workspace;

  Api? _resolveApi(SettingsController? controller) =>
      widget.api ?? widget.workspace?.hostSpace?.api ?? controller?.localApi;

  String? get _effectivePairingCode {
    if (_code.text.trim().isNotEmpty) {
      return resolvePairingCodeInput(_code.text);
    }
    return _scannedLongCode;
  }

  void _onSpaceChanged() {
    final space = _watchedSpace;
    if (space != null && space.wsServers && _pairingPoll != null) {
      _pairingPoll?.cancel();
      _pairingPoll = null;
    }
  }

  void _syncFromPush() {
    final started = _pairingStarted;
    final space = _watchedSpace;
    if (!mounted || started == null || space == null) return;
    final list = space.remoteSnapshots.value;
    if (list == null) return;
    final found = list.where((item) => item.id == started.id).firstOrNull;
    if (found == null) return;
    if (found.pairing == null) {
      unawaited(_finishConnected(found));
      return;
    }
    setState(() {
      _pairingCurrent = found;
      _pairingStatusError = null;
    });
  }

  Future<void> _pollPairingStatus() async {
    final started = _pairingStarted;
    final api = _resolveApi(SettingsScope.maybeOf(context));
    if (started == null || api == null) return;
    try {
      final json = await api.get<Map<String, dynamic>>('/servers/${Uri.encodeComponent(started.id)}');
      final current = RemoteServer.fromJson(json);
      if (!mounted) return;
      if (current.pairing == null) {
        await _finishConnected(current);
        return;
      }
      setState(() {
        _pairingCurrent = current;
        _pairingStatusError = null;
      });
    } catch (failure) {
      if (mounted) {
        setState(() => _pairingStatusError = failure is ApiError ? failure.message : '$failure');
      }
    }
  }

  Future<void> _finishConnected(RemoteServer connected) async {
    _pairingPoll?.cancel();
    _pairingPoll = null;
    final controller = SettingsScope.maybeOf(context);
    final ws = _resolveWorkspace(controller);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _bridgingDirectId = null;
      _error = null;
      _pairingStarted = null;
      _pairingCurrent = null;
      _pairingStatusError = null;
      _scannedLongCode = null;
      _connectedName = connected.name;
      _url.clear();
      _token.clear();
      _code.clear();
    });
    if (ws != null) {
      unawaited(ws.reloadServers());
    }
    await widget.onConnected(connected);
  }

  Future<void> _bridgeSavedServer(Server srv) async {
    final controller = SettingsScope.maybeOf(context);
    final api = _resolveApi(controller);
    final ws = _resolveWorkspace(controller);
    if (_busy || api == null) return;
    setState(() {
      _busy = true;
      _bridgingDirectId = srv.id;
      _error = null;
      _connectedName = null;
    });
    try {
      final connected = await bridgeDirectServerToLocalRelay(
        localApi: api,
        direct: srv,
        workspace: ws,
        directApiBuilder: widget.directApiBuilder,
      );
      if (!mounted) return;
      await _finishConnected(connected);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _bridgingDirectId = null;
        if (_url.text.trim().isEmpty) _url.text = srv.address;
        _error = switch (err) {
          FormatException(:final message) => message,
          ApiError(:final message) => message,
          _ => '$err',
        };
      });
    }
  }

  Future<void> _cancelPairing() async {
    final started = _pairingStarted;
    _pairingPoll?.cancel();
    _pairingPoll = null;
    final controller = SettingsScope.maybeOf(context);
    final api = _resolveApi(controller);
    final ws = _resolveWorkspace(controller);
    setState(() {
      _pairingStarted = null;
      _pairingCurrent = null;
      _pairingStatusError = null;
      _error = null;
    });
    if (started != null && api != null) {
      try {
        await api.delete<Object?>('/servers/${Uri.encodeComponent(started.id)}/pairing');
      } catch (_) {}
      if (ws != null) unawaited(ws.reloadServers());
    }
  }

  Future<void> _submit() async {
    final controller = SettingsScope.maybeOf(context);
    final api = _resolveApi(controller);
    if (_busy || api == null) return;
    final rawUrl = _url.text.trim();
    final hasScannedLong = _scannedLongCode != null && _code.text.trim().isEmpty;
    final code = _effectivePairingCode ?? '';
    final credReady = _byCode ? code.isNotEmpty : _token.text.trim().isNotEmpty;
    if (rawUrl.isEmpty || !credReady) return;
    if (hasScannedLong && isLoopbackHost(rawUrl)) {
      setState(() => _error = scannedLoopbackNeedsLanMessage);
      _urlFocus.requestFocus();
      return;
    }
    String? cleanTok;
    if (!_byCode) {
      cleanTok = cleanToken(_token.text);
      if (cleanTok == null) {
        setState(() => _error = '访问令牌格式有误');
        return;
      }
    }
    setState(() {
      _busy = true;
      _error = null;
      _connectedName = null;
    });
    try {
      final payload = _byCode ? {'url': rawUrl, 'code': code} : {'url': rawUrl, 'token': cleanTok!};
      final result = await api.post<Map<String, dynamic>>('/servers', payload);
      if (!mounted) return;
      final pairing = result['pairing'];
      if (pairing == null) {
        await _finishConnected(RemoteServer.fromJson(result));
        return;
      }
      setState(() {
        _busy = false;
        _pairingStarted = (
          id: result['id'] as String,
          pairing: pairing is Map
              ? ServerPairing.fromJson(pairing.cast<String, dynamic>())
              : const ServerPairing(check: '', expiresAt: 0),
        );
        _pairingCurrent = null;
        _pairingStatusError = null;
      });
      final space = _watchedSpace;
      if (space != null && space.wsServers) {
        _syncFromPush();
      } else {
        _pairingPoll?.cancel();
        _pairingPoll = Timer.periodic(const Duration(milliseconds: 1500), (_) => _pollPairingStatus());
      }
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = failure is ApiError ? failure.message : '$failure';
      });
    }
  }

  Future<void> _scan(PairScanner scan) async {
    final link = await scan(context);
    if (!mounted || _busy) return;
    if (link == null) {
      if (consumeQrManualPairingRequest()) {
        setState(() {
          _scannedLongCode = null;
          _authTab = 'code';
          _error = null;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _codeFocus.requestFocus();
        });
      }
      return;
    }
    final resolved = resolveScannedPairTarget(currentInput: _url.text, scanned: link);
    if (resolved.needsLanAddress) {
      setState(() {
        _url.text = '';
        _scannedLongCode = resolved.code;
        _code.clear();
        _authTab = 'code';
        _error = scannedLoopbackNeedsLanMessage;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _urlFocus.requestFocus();
      });
      return;
    }
    setState(() {
      _url.text = resolved.address;
      _scannedLongCode = resolved.code;
      _code.clear();
      _authTab = 'code';
      _error = null;
    });
    await _submit();
  }

  List<Server> _quickFillServers(SettingsController? controller) {
    if (!widget.showSavedDirectServers) return const [];
    final servers = widget.workspace?.servers ?? controller?.servers;
    if (servers == null) return const [];
    final activeId = servers.active?.id;
    final localBackendId = widget.workspace?.hostSpace?.info?.backendId ?? controller?.localInfo?.backendId;
    final existingUrls = {
      for (final u in widget.existingUrls)
        if (u.trim().isNotEmpty) normalizePoolServerUrl(u),
    };
    final seen = <String>{};
    final out = <Server>[];
    for (final item in servers.list) {
      if (item.id == activeId || item.id == localBackendId || item.usesBridgedRoute) continue;
      if (widget.existingBackendIds.contains(item.id)) continue;
      final addr = item.address.trim();
      if (addr.isEmpty || isLoopbackAddress(addr)) continue;
      final norm = normalizePoolServerUrl(addr);
      if (existingUrls.contains(norm) || !seen.add(norm)) continue;
      out.add(item);
    }
    return out;
  }

  Widget _buildTokenField(TapColors c, double k) {
    final shown = !_token.masked;
    void toggle() => _token.masked = !_token.masked;
    return Stack(
      children: [
        LabeledField(
          label: '访问令牌',
          controller: _token,
          placeholder: '粘贴远程内核生成的访问令牌',
          mono: true,
          onSubmitted: (_) => _submit(),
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
              onTap: toggle,
              radius: TapSizes.radiusSm * k,
              unit: k,
              child: Semantics(
                container: true,
                button: true,
                label: shown ? '隐藏访问令牌' : '显示访问令牌',
                excludeSemantics: true,
                onTap: toggle,
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: toggle,
                    child: ColoredBox(
                      color: c.bg,
                      child: Center(
                        child: TapIconView(shown ? TapIcon.eyeOff : TapIcon.eye, size: 15 * k, color: c.mutedFg),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.maybeOf(context);
    if (controller != null && controller.viewingRelay) return const SizedBox.shrink();
    final api = _resolveApi(controller);
    if (api == null) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final urlScale = UiScale.touchOf(context) ? 1.0 : desktopPx;

    final started = _pairingStarted;
    final pairingFailed = _pairingCurrent?.pairing?.error ?? _pairingStatusError;
    final quickServers = _quickFillServers(controller);
    final scan = pairScanner;
    final hasScannedLong = _scannedLongCode != null && _code.text.trim().isEmpty;
    final urlReady = _url.text.trim().isNotEmpty && !(hasScannedLong && isLoopbackHost(_url.text));
    final credReady = _byCode ? _effectivePairingCode != null : _token.text.trim().isNotEmpty;
    final ready = !_busy && urlReady && credReady;

    Widget content;
    if (started != null) {
      if (pairingFailed != null) {
        content = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            Text(
              widget.title,
              style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
            ),
            FormError(pairingFailed),
            InlineActions(
              children: [TapButton(label: '重新填写', onPressed: () => unawaited(_cancelPairing()))],
            ),
          ],
        );
      } else {
        final by = started.pairing.by;
        content = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            Text(
              '请在「${by != null && by.isNotEmpty ? by : '远程执行内核'}」上核对数字并点击「允许」。该页面显示的数字应为',
              textAlign: TextAlign.center,
              style: TapText.sans(12.5357, height: 20.0571, color: c.mutedFg),
            ),
            Semantics(
              label: '核对数字 ${started.pairing.check}',
              excludeSemantics: true,
              child: Padding(
                padding: EdgeInsets.only(top: 4 * k),
                child: Text(
                  started.pairing.check,
                  textAlign: TextAlign.center,
                  style: TapText.mono(28.0, weight: FontWeight.w600, color: c.fg).copyWith(letterSpacing: 28.0 * 0.14),
                ),
              ),
            ),
            Semantics(
              liveRegion: true,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 8 * k,
                children: [
                  Spinner(size: 14 * k, color: c.mutedFg),
                  Text('等待远程内核确认…', style: TapText.sans(12.0714, height: 18.0, color: c.mutedFg)),
                ],
              ),
            ),
            if (_url.text.trim().isNotEmpty)
              Text(
                '连接地址：${_url.text.trim()}',
                textAlign: TextAlign.center,
                style: TapText.mono(11.1429, height: 17.0, color: c.mutedFg),
              ),
            InlineActions(
              children: [TapButton(label: '取消 / 修改地址', small: true, onPressed: () => unawaited(_cancelPairing()))],
            ),
          ],
        );
      }
    } else {
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Text(
            widget.title,
            style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
          ),
          Text('由本机主动连接远程执行内核并建立反向同步通道，无需开放本机端口，也无需在远程内核添加本机。${widget.note ?? ''}', style: settingsNoteStyle(c)),
          if (_connectedName != null)
            Semantics(
              liveRegion: true,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 6 * k,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: 1.5 * k),
                    child: TapIconView(TapIcon.check, size: 15, stroke: 2, color: c.success),
                  ),
                  Expanded(
                    child: Text(
                      '已连接「$_connectedName」，${widget.nextStep}',
                      style: TapText.sans(12.0714, height: 18.0, color: c.success),
                    ),
                  ),
                ],
              ),
            ),
          if (quickServers.isNotEmpty)
            Container(
              padding: EdgeInsets.all(10 * k),
              decoration: BoxDecoration(
                color: c.muted,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  Text(
                    '此设备已连接的远程服务器（可一键建立本机通道）',
                    style: TapText.sans(11.6071, height: 17.0, weight: FontWeight.w500, color: c.fg2),
                  ),
                  for (final srv in quickServers)
                    Row(
                      spacing: 8 * k,
                      children: [
                        TapIconView(TapIcon.server, size: 14 * k, color: c.mutedFg),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                srv.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(12.0714, height: 18.0, weight: FontWeight.w500, color: c.fg),
                              ),
                              Text(
                                srv.displayAddress,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.mono(10.6786, height: 15.5, color: c.mutedFg),
                              ),
                            ],
                          ),
                        ),
                        TapButton(
                          label: '填入网址',
                          small: true,
                          onPressed: _busy
                              ? null
                              : () => setState(() {
                                  _url.text = srv.address;
                                  _error = null;
                                }),
                        ),
                        TapButton(
                          label: _bridgingDirectId == srv.id ? '正在连接…' : '一键连接',
                          primary: true,
                          small: true,
                          busy: _bridgingDirectId == srv.id,
                          onPressed: _busy || srv.token.trim().isEmpty
                              ? null
                              : () => unawaited(_bridgeSavedServer(srv)),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          SettingsSeg<String>(
            label: '验证方式',
            value: scan == null && _authTab == 'scan' ? 'code' : _authTab,
            stretch: true,
            options: [const ('token', '访问令牌'), const ('code', '8 位配对码'), if (scan != null) const ('scan', '扫码连接')],
            onChanged: _busy
                ? null
                : (next) {
                    setState(() {
                      _authTab = next;
                      _error = null;
                    });
                    if (next == 'scan' && scan != null) {
                      unawaited(_scan(scan));
                    }
                  },
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Stack(
                children: [
                  Semantics(
                    label: '远程内核网址',
                    textField: true,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        ExcludeSemantics(
                          child: Text(
                            '远程内核网址',
                            style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
                          ),
                        ),
                        SizedBox(height: 6 * urlScale),
                        FieldBox(
                          controller: _url,
                          focus: _urlFocus,
                          placeholder: 'https:// 或 192.168.1.20:3001',
                          keyboard: TextInputType.url,
                          onSubmitted: (_) => _submit(),
                        ),
                      ],
                    ),
                  ),
                  Positioned(
                    top: 0,
                    right: 0,
                    height: 17.4107,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: TailscaleTriggerLink(controller: _tailscale, api: api, disabled: _busy),
                    ),
                  ),
                ],
              ),
              TailscalePeerPanel(
                controller: _tailscale,
                api: api,
                urlController: _url,
                disabled: _busy,
                onPickUrl: (pickedUrl) {
                  setState(() {
                    _url.text = pickedUrl;
                    _error = null;
                  });
                },
              ),
            ],
          ),
          if (_authTab == 'scan' && scan != null)
            Container(
              padding: EdgeInsets.all(14 * k),
              decoration: BoxDecoration(
                color: c.surface,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.center,
                spacing: 10 * k,
                children: [
                  TapIconView(TapIcon.qrCode, size: 24 * k, color: c.brand),
                  Text(
                    '扫描远程执行内核上的配对二维码，识别后将自动建立本机到远程内核的外连通道。',
                    textAlign: TextAlign.center,
                    style: TapText.sans(11.6071, height: 17.5, color: c.fg2),
                  ),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8 * k,
                    runSpacing: 8 * k,
                    children: [
                      TapButton(
                        label: '扫描二维码',
                        icon: TapIcon.camera,
                        primary: true,
                        onPressed: _busy ? null : () => _scan(scan),
                      ),
                      TapButton(
                        label: '手动输入配对码',
                        icon: TapIcon.keyboard,
                        onPressed: _busy
                            ? null
                            : () {
                                setState(() {
                                  _authTab = 'code';
                                  _error = null;
                                });
                                WidgetsBinding.instance.addPostFrameCallback((_) {
                                  if (mounted) _codeFocus.requestFocus();
                                });
                              },
                      ),
                    ],
                  ),
                ],
              ),
            )
          else if (_byCode) ...[
            if (hasScannedLong)
              ScannedPairingCard(
                onClearToManual: () {
                  setState(() {
                    _scannedLongCode = null;
                    _error = null;
                  });
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _codeFocus.requestFocus();
                  });
                },
              ),
            PairingCodeBoxes(
              label: '配对码',
              controller: _code,
              focusNode: _codeFocus,
              enabled: !_busy,
              hintRight: hasScannedLong ? '也可输入 8 位配对码覆盖' : '不区分大小写 · 支持粘贴',
              onChanged: (val) {
                if (_scannedLongCode != null && val.trim().isNotEmpty) {
                  setState(() => _scannedLongCode = null);
                }
              },
              onSubmitted: (_) => _submit(),
            ),
            Text('在远程执行内核已登录的页面打开「设置 → 访问与连接 → 设备与访问令牌」或「局域网访问」，生成 8 位配对码后填入此处。', style: settingsNoteStyle(c)),
          ] else
            _buildTokenField(c, k),
          if (_error != null) FormError(_error!),
          if (!(_authTab == 'scan' && scan != null))
            InlineActions(
              children: [
                TapButton(
                  label: (_busy && _bridgingDirectId == null) ? '正在连接…' : '连接远程内核',
                  primary: true,
                  busy: _busy && _bridgingDirectId == null,
                  onPressed: ready ? _submit : null,
                ),
                if (scan != null)
                  TapButton(label: '扫描二维码', icon: TapIcon.camera, onPressed: _busy ? null : () => _scan(scan)),
              ],
            ),
          if (widget.showLegacyFold &&
              (widget.legacyExtra != null || (widget.onLegacyRefresh != null && controller != null)))
            Disclosure(
              summary: '兼容旧版：由对方内核主动连接本机',
              open: _legacyOpen,
              onToggle: () => setState(() => _legacyOpen = !_legacyOpen),
              child: Padding(
                padding: EdgeInsets.only(top: 6 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12 * k,
                  children: [
                    ?widget.legacyExtra,
                    if (widget.onLegacyRefresh != null && controller != null)
                      PoolPeerInvite(
                        key: const ValueKey('pool-legacy-invite'),
                        title: '由对方内核主动连接本机',
                        peers: widget.legacyPeers,
                        onRefresh: widget.onLegacyRefresh!,
                        nextStep: widget.legacyNextStep ?? widget.nextStep,
                        boxed: false,
                      ),
                  ],
                ),
              ),
            ),
        ],
      );
    }

    if (!widget.boxed) return content;
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: content,
    );
  }
}

enum _Mode { idle, pairing, token }

/// 兼容旧版的被动连接入口（「生成配对码」与「新建访问凭据」，等待对方内核主动连接本机并完成登记）。
class PoolPeerInvite extends StatefulWidget {
  const PoolPeerInvite({
    super.key,
    required this.title,
    required this.peers,
    required this.onRefresh,
    required this.nextStep,
    this.note,
    this.boxed = true,
  });

  final String title;
  final List<PoolPeer> peers;
  final Future<void> Function() onRefresh;
  final String nextStep;
  final String? note;
  final bool boxed;

  @override
  State<PoolPeerInvite> createState() => _PoolPeerInviteState();
}

class _PoolPeerInviteState extends State<PoolPeerInvite> {
  var _mode = _Mode.idle;
  Map<String, bool>? _baseline;
  String? _granted;
  List<PoolPeer> _arrived = const [];
  Timer? _poll;
  var _left = 0;
  var _timedOut = false;
  var _refreshing = false;
  var _reading = false;
  AppLifecycleListener? _life;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: _onResume);
  }

  @override
  void dispose() {
    _poll?.cancel();
    _life?.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant PoolPeerInvite old) {
    super.didUpdateWidget(old);
    final baseline = _baseline;
    if (baseline == null || identical(old.peers, widget.peers)) return;
    final arrived = newlyRegisteredPeers(baseline, widget.peers);
    if (arrived.isEmpty) return;
    _arrived = arrived;
    _timedOut = false;
    _stopPoll();
    _baseline = poolPeerBaseline(widget.peers);
  }

  void _stopPoll() {
    _poll?.cancel();
    _poll = null;
  }

  void _enter(_Mode mode) {
    setState(() {
      _mode = mode;
      if (_poll == null) {
        _baseline = poolPeerBaseline(widget.peers);
        _arrived = const [];
        _granted = null;
        _timedOut = false;
      }
    });
  }

  void _close() => setState(() => _mode = _Mode.idle);

  void _approved(String name) {
    setState(() => _mode = _Mode.idle);
    _wait('已允许「$name」连接本机。');
  }

  void _tokenCreated(String label) => _wait('已新建访问凭据「$label」。');

  void _wait(String granted) {
    _stopPoll();
    setState(() {
      _baseline ??= poolPeerBaseline(widget.peers);
      _granted = granted;
      _arrived = const [];
      _timedOut = false;
      _left = poolInvitePollTimes;
    });
    _poll = Timer.periodic(poolInvitePoll, (_) => _tick());
  }

  void _tick() {
    if (!mounted) return;
    final life = WidgetsBinding.instance.lifecycleState;
    final away = life == AppLifecycleState.paused || life == AppLifecycleState.hidden;
    if (TickerMode.valuesOf(context).enabled && !away) unawaited(_read());
    if (--_left <= 0 && _poll != null) {
      _stopPoll();
      setState(() => _timedOut = true);
    }
  }

  Future<void> _read() async {
    if (_reading) return;
    _reading = true;
    try {
      await widget.onRefresh();
    } catch (_) {
    } finally {
      _reading = false;
    }
  }

  void _onResume() {
    if (_poll != null || _timedOut) unawaited(_read());
  }

  Future<void> _refresh() async {
    setState(() => _refreshing = true);
    await _read();
    if (mounted) setState(() => _refreshing = false);
  }

  static String? _address(SettingsController controller) {
    final server = controller.local.server;
    if (server.address.isEmpty || server.usesBridgedRoute) return null;
    return server.address;
  }

  Widget? _status(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final text = TapText.sans(12.0714, height: 18.0, color: c.fg2);
    if (_arrived.isNotEmpty) {
      final names = _arrived.map((peer) => '「${peer.name}」').join('、');
      return Semantics(
        liveRegion: true,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 1.5 * k),
              child: TapIconView(TapIcon.check, size: 15, stroke: 2, color: c.success),
            ),
            Expanded(
              child: Text('$names已登记，${widget.nextStep}', style: text.copyWith(color: c.success)),
            ),
          ],
        ),
      );
    }
    if (_poll != null) {
      return Semantics(
        liveRegion: true,
        child: Row(
          spacing: 8 * k,
          children: [
            Spinner(size: 14 * k, color: c.mutedFg),
            Expanded(child: Text('${_granted ?? ''}正在等待对方添加本机并完成登记…', style: text)),
          ],
        ),
      );
    }
    if (_timedOut) {
      return Row(
        spacing: 10 * k,
        children: [
          Expanded(child: Text('${_granted ?? ''}尚未收到对方的登记。对方添加本机后，点击「刷新」。', style: text)),
          TapButton(label: '刷新', small: true, busy: _refreshing, onPressed: _refreshing ? null : _refresh),
        ],
      );
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.read(context);
    if (controller.viewingRelay) return const SizedBox.shrink();
    final info = controller.localInfo;
    final canPair = info?.can('pairing') ?? false;
    final canToken = info?.can('devices') ?? false;
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final address = _address(controller);
    final status = _status(context);
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [
        Text(
          widget.title,
          style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
        ),
        Text(
          '在另一台执行内核的「设置 → 访问与连接 → 服务器」中添加本机，填写本机网址与配对码（或访问凭据）。'
          '对方连接后会自动登记，出现在可选的执行内核中。${widget.note ?? ''}',
          style: settingsNoteStyle(c),
        ),
        if (address != null)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6 * k,
            children: [
              Text('本机网址', style: settingsTitleStyle(c)),
              CopyBox(text: address),
              if (isLoopbackAddress(address))
                Text(
                  '此网址仅限本机访问。请填写对方能够访问的本机地址，例如局域网或 Tailscale 地址。',
                  style: settingsNoteStyle(c).copyWith(color: c.warning),
                ),
            ],
          ),
        switch (_mode) {
          _Mode.idle => InlineActions(
            children: [
              if (canPair)
                TapButton(label: '生成配对码', icon: TapIcon.qrCode, iconSize: 15, onPressed: () => _enter(_Mode.pairing)),
              if (canToken)
                TapButton(label: '新建访问凭据', icon: TapIcon.keyRound, iconSize: 15, onPressed: () => _enter(_Mode.token)),
            ],
          ),
          _Mode.pairing => PairDevice(purpose: AccessFor.kernel, onApproved: _approved, onClosed: _close),
          _Mode.token => CreateTokenForm(purpose: AccessFor.kernel, onCreated: _tokenCreated, onClosed: _close),
        },
        ?status,
      ],
    );
    if (!widget.boxed) return body;
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: body,
    );
  }
}
