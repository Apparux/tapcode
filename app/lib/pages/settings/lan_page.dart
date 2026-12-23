// 設定「访问与连接 → 局域网访问」（SectionId.lan）：
// 1. macOS／Windows 桌面端管理本機執行內核時：提供「允许局域网访问」開關、監聽範圍（所有網卡 0.0.0.0／已偵測區域網與 Tailscale 網卡／自訂 IPv4:端口）
//    與連接埠設定，採用行內精簡確認列（不整頁替換），開啟後即於下方卡片提供區域網／Tailscale 分段切換與一次性掃碼配對。
// 2. Linux 網頁版或遠端直連執行內核時：顯示後端回報的當前監聽位址與網卡位址、可複製的 `TAP_CODE_LISTEN` 與 `tailscale serve` 配置命令；
//    若該伺服器已監聽區域網或 Tailscale 位址，直接提供同一張一次性掃碼配對接入卡。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/address.dart' show hostOf;
import '../../api/api.dart' show Api, ApiError, Info;
import '../../logic/local_service.dart';
import '../../logic/pair_link.dart' show isLoopbackHost;
import '../../logic/settings_nav.dart' show SectionId;
import '../../platform/local_service.dart' show LocalService;
import '../../state/servers.dart';
import '../../state/service_manager.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show ChoiceItem, ChoiceList, FieldSet, cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import 'appearance_page.dart' show SectionOpener;
import 'device_page.dart' show CopyBox, PairDevice;
import 'parts.dart';
import 'settings.dart';

class LanAccessPage extends StatefulWidget {
  const LanAccessPage({super.key, this.manager, this.probeBackendId});

  final ServiceManager? manager;
  final Future<String?> Function(String address, String token)? probeBackendId;

  @override
  State<LanAccessPage> createState() => _LanAccessPageState();
}

class _LanAccessPageState extends State<LanAccessPage> {
  static const _modeWildcard = '0.0.0.0';
  static const _modeCustom = 'custom';

  ServiceManager? _manager;
  bool get _windows => LocalService.windowsHost;

  final _portController = TextEditingController(text: '3001');
  final _customController = TextEditingController();

  ServiceSnapshot? _status;
  ServiceAction? _busy;
  String? _pendingLanAddress;
  String? _error;
  String? _notice;

  bool _lanDraftOpen = false;
  String _lanMode = _modeWildcard;
  String? _lanFieldError;

  bool _managesLocalKernel(SettingsController controller) {
    if (!LocalService.supported && widget.manager == null) return false;
    final addr = controller.local.server.address.trim();
    return addr.isEmpty || isLoopbackHost(addr);
  }

  ServiceManager _ensureManager() => _manager ??= widget.manager ?? LocalServiceManager();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = SettingsScope.of(context);
    if (_managesLocalKernel(controller) && _status == null && _busy == null && _error == null) {
      unawaited(_readStatus());
    }
  }

  @override
  void dispose() {
    _portController.dispose();
    _customController.dispose();
    super.dispose();
  }

  List<String> _mergedLanAddresses(ServiceSnapshot? status, SettingsController controller) {
    final out = <String>[];
    final seen = <String>{};
    for (final ip in [
      ...?status?.lanAddresses,
      ...?controller.localInfo?.lanAddresses,
      ...?controller.local.info?.lanAddresses,
    ]) {
      final trimmed = ip.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) out.add(trimmed);
    }
    return out;
  }

  void _syncLanDraft(ServiceSnapshot? status) {
    if (status == null || status.phase == ServicePhase.absent) {
      _lanDraftOpen = false;
      _lanFieldError = null;
      return;
    }
    final parsed = tryParseLocalListen(status.address);
    final port = localListenPortOrDefault(status.address);
    _portController.text = '$port';
    _lanFieldError = null;
    final isRunning = status.phase == ServicePhase.running;
    if (!isLocalLanAccessEnabled(status.address, running: isRunning)) {
      _lanDraftOpen = false;
      _lanMode = _modeWildcard;
      _customController.text = '';
      return;
    }
    _lanDraftOpen = true;
    if (parsed != null && parsed.isWildcard) {
      _lanMode = _modeWildcard;
      _customController.text = '';
    } else if (parsed != null && status.lanAddresses.contains(parsed.host)) {
      _lanMode = parsed.host;
      _customController.text = '';
    } else {
      _lanMode = _modeCustom;
      _customController.text = parsed?.formatted ?? status.address.trim();
    }
  }

  Future<void> _readStatus() async {
    if (_busy != null) return;
    setState(() {
      _busy = ServiceAction.status;
      _error = null;
    });
    try {
      final status = await _ensureManager().perform(ServiceAction.status);
      if (!mounted) return;
      setState(() {
        _status = status;
        _syncLanDraft(status);
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error is PlatformException ? error.message ?? '无法读取执行内核监听状态' : '无法读取执行内核监听状态';
      });
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  static Future<String?> _defaultProbeBackendId(String address, String token) async {
    final info = await Info.read(Api(address, token));
    return info.backendId.isEmpty ? null : info.backendId;
  }

  static String? _loopbackHostForPort(String rawAddress, int port) {
    final uri = Uri.tryParse(rawAddress.trim());
    if (uri == null || uri.scheme != 'http' || uri.hasQuery || uri.hasFragment) return null;
    if (uri.path.isNotEmpty && uri.path != '/') return null;
    if (uri.port != port) return null;
    if (uri.host != '127.0.0.1' && uri.host != 'localhost') return null;
    return uri.host;
  }

  Future<void> _syncSavedLocalServerPort(Servers servers, {required int oldPort, required int newPort}) async {
    if (oldPort == newPort) return;
    final probe = widget.probeBackendId ?? _defaultProbeBackendId;
    for (final server in servers.list.toList()) {
      if (server.id.isEmpty) continue;
      final host =
          _loopbackHostForPort(server.address, oldPort) ??
          (server.manualRoute == null ? null : _loopbackHostForPort(server.manualRoute!.address, oldPort));
      if (host == null) continue;
      final nextUrl = 'http://$host:$newPort';
      String? backendId;
      try {
        backendId = await probe(nextUrl, server.token);
      } catch (_) {
        continue;
      }
      if (backendId != server.id) continue;
      await servers.update(server.id, (current) {
        final addrHost = _loopbackHostForPort(current.address, oldPort);
        final nextAddress = addrHost != null ? 'http://$addrHost:$newPort' : current.address;
        final nextRoutes = [
          for (final route in current.routes)
            if (route is ManualServerRoute && _loopbackHostForPort(route.address, oldPort) != null)
              ManualServerRoute(address: 'http://${_loopbackHostForPort(route.address, oldPort)!}:$newPort')
            else
              route,
        ];
        return current.copyWith(address: nextAddress, routes: nextRoutes);
      });
    }
  }

  Future<void> _applyListenAddress(
    SettingsController controller,
    String targetAddress, {
    required bool closingLan,
  }) async {
    if (_busy != null) return;
    final previousAddress = _status?.address ?? '';
    final hadPrevious = previousAddress.trim().isNotEmpty;
    final previousPort = localListenPortOrDefault(previousAddress);
    setState(() {
      _busy = ServiceAction.configureListen;
      _pendingLanAddress = null;
      _lanFieldError = null;
      _error = null;
      _notice = null;
    });
    try {
      final status = await _ensureManager().perform(ServiceAction.configureListen, address: targetAddress);
      final newPort = localListenPortOrDefault(status.address);
      if (hadPrevious && status.phase == ServicePhase.running && newPort != previousPort) {
        try {
          await _syncSavedLocalServerPort(controller.servers, oldPort: previousPort, newPort: newPort);
        } catch (_) {}
      }
      controller.loadInfo();
      if (!mounted) return;
      setState(() {
        _status = status;
        _syncLanDraft(status);
        final running = status.phase == ServicePhase.running;
        _notice = closingLan
            ? (running ? '已关闭局域网访问并恢复仅本机监听' : '已关闭局域网访问')
            : (running ? '已更新监听地址并重新启动执行内核' : '已保存监听地址，启动执行内核后生效');
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is PlatformException
              ? error.message ?? '更新监听地址失败'
              : error is ApiError
              ? error.message
              : '更新监听地址失败';
        });
      }
      try {
        final latest = await _ensureManager().read();
        if (mounted) setState(() => _status = latest);
      } catch (_) {}
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  void _toggleLanSwitch(SettingsController controller, bool next, ServiceSnapshot status) {
    final activeLan = isLocalLanAccessEnabled(status.address, running: status.phase == ServicePhase.running);
    if (next) {
      setState(() {
        _lanDraftOpen = true;
        _lanFieldError = null;
        _pendingLanAddress = null;
        if (!activeLan) {
          _lanMode = _modeWildcard;
          _portController.text = '${localListenPortOrDefault(status.address)}';
        }
      });
      return;
    }
    if (!activeLan) {
      setState(() {
        _pendingLanAddress = null;
        _syncLanDraft(status);
      });
      return;
    }
    final port = localListenPortOrDefault(status.address);
    unawaited(_applyListenAddress(controller, '127.0.0.1:$port', closingLan: true));
  }

  void _requestApplyLan(SettingsController controller, ServiceSnapshot status) {
    if (_busy != null) return;
    final ParsedLocalListen target;
    if (_lanMode == _modeCustom) {
      final checked = validateLocalListenAddress(_customController.text);
      if (checked.error != null) {
        setState(() => _lanFieldError = checked.error);
        return;
      }
      target = checked.parsed!;
    } else {
      final portCheck = validateLocalListenPort(_portController.text);
      if (portCheck.error != null) {
        setState(() => _lanFieldError = portCheck.error);
        return;
      }
      final checked = validateLocalListenAddress('$_lanMode:${portCheck.port!}');
      if (checked.error != null) {
        setState(() => _lanFieldError = checked.error);
        return;
      }
      target = checked.parsed!;
    }

    final currentNormalized = tryParseLocalListen(status.address)?.formatted ?? status.address;
    if (target.formatted == currentNormalized) {
      setState(() {
        _pendingLanAddress = null;
        _syncLanDraft(status);
      });
      return;
    }
    if (target.isLanEnabled) {
      setState(() {
        _lanFieldError = null;
        _error = null;
        _pendingLanAddress = target.formatted;
      });
      return;
    }
    unawaited(
      _applyListenAddress(
        controller,
        target.formatted,
        closingLan: isLocalLanAccessEnabled(status.address, running: status.phase == ServicePhase.running),
      ),
    );
  }

  String? _draftCandidateFormatted() {
    if (_lanMode == _modeCustom) {
      return validateLocalListenAddress(_customController.text).parsed?.formatted;
    }
    final port = validateLocalListenPort(_portController.text).port;
    if (port == null) return null;
    return validateLocalListenAddress('$_lanMode:$port').parsed?.formatted;
  }

  bool _hasLanDraftChanges(ServiceSnapshot status) {
    final activeLan = isLocalLanAccessEnabled(status.address, running: status.phase == ServicePhase.running);
    if (!activeLan && _lanDraftOpen) return true;
    if (!_lanDraftOpen) return false;
    final currentTrimmed = status.address.trim();
    if (_lanMode == _modeCustom && _customController.text.trim() == currentTrimmed) return false;
    final currentNormalized = tryParseLocalListen(currentTrimmed)?.formatted ?? currentTrimmed;
    final draft = _draftCandidateFormatted();
    if (draft == null) return true;
    return draft != currentNormalized;
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    if (_managesLocalKernel(controller)) {
      return _buildDesktopLocal(context, controller);
    }
    return _buildRemoteOrWeb(context, controller);
  }

  Widget _buildDesktopLocal(BuildContext context, SettingsController controller) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final status = _status;
    if (status == null) {
      if (_error != null) {
        return SettingsSections(
          children: [
            FormError(_error!),
            Align(
              alignment: Alignment.centerLeft,
              child: TapButton(label: '重新读取', icon: TapIcon.refreshCw, onPressed: _readStatus),
            ),
          ],
        );
      }
      return const SettingsLoading();
    }
    if (status.phase == ServicePhase.absent) {
      return SettingsSection(
        title: '监听状态与范围',
        children: [
          SettingRow(
            title: '当前主机尚未安装执行内核',
            note: '前往「版本与更新」安装并启动执行内核后，可在此开启局域网或 Tailscale 访问。',
            trailing: SectionOpener.of(context) == null
                ? null
                : TapButton(
                    label: '前往安装',
                    small: true,
                    primary: true,
                    onPressed: () {
                      final controller = SettingsScope.read(context);
                      SectionOpener.of(context)?.call(SectionId.update);
                      controller.highlightItem('version');
                    },
                  ),
          ),
        ],
      );
    }

    final isRunning = status.phase == ServicePhase.running;
    final activeLan = isLocalLanAccessEnabled(status.address, running: isRunning);
    final mergedLan = _mergedLanAddresses(status, controller);
    final invalidListen = isInvalidLocalListen(status.address);
    final unavailable = isLocalLanAddressUnavailable(
      status.address,
      mergedLan,
      running: isRunning,
      addressAvailable: status.addressAvailable,
    );
    final currentAddrText = status.address.isEmpty ? '127.0.0.1:3001' : status.address;
    final statusPill = !isRunning
        ? MetricPill(text: '已停止 · $currentAddrText', tone: MetricTone.warning)
        : activeLan
        ? MetricPill(text: '运行中 · $currentAddrText', tone: MetricTone.success, dot: true)
        : MetricPill(text: '仅本机 · $currentAddrText', tone: MetricTone.neutral, dot: true);

    final portPreview = validateLocalListenPort(_portController.text).port ?? localListenPortOrDefault(status.address);
    final choiceItems = <ChoiceItem<String>>[
      ChoiceItem(value: _modeWildcard, title: '所有网卡 0.0.0.0', note: '0.0.0.0:$portPreview（含局域网与 Tailscale）'),
      for (final (idx, ip) in mergedLan.indexed)
        () {
          final ts = isTailscaleIpv4(ip);
          final ifName = status.lanInterfaces[ip];
          final title = ts
              ? (ifName != null && ifName.isNotEmpty ? 'Tailscale 网卡（$ifName）' : 'Tailscale 网卡')
              : (ifName != null && ifName.isNotEmpty
                    ? '局域网网卡（$ifName）'
                    : mergedLan.length > 1
                    ? '局域网网卡 ${idx + 1}'
                    : '局域网网卡');
          return ChoiceItem<String>(value: ip, title: title, note: '$ip:$portPreview');
        }(),
      const ChoiceItem(value: _modeCustom, title: '自定义 IPv4:端口', note: '手动填写指定网卡地址与端口'),
    ];
    final validModes = {for (final item in choiceItems) item.value};
    final selectedMode = validModes.contains(_lanMode) ? _lanMode : _modeCustom;
    final hasChanges = _hasLanDraftChanges(status);
    final endpoints = !isRunning || unavailable || invalidListen
        ? const <ReachableLanEndpoint>[]
        : buildReachableLanEndpoints(listenAddress: status.address, lanAddresses: mergedLan);

    return SettingsSections(
      children: [
        SettingAnchor(
          ids: const {'lan-access'},
          child: SettingsSection(
            title: '监听状态与范围',
            note: '局域网内采用 HTTP 明文传输，仅建议在可信的家庭或办公网络开启；离开可信网络前请关闭。${localLanFirewallNote(windows: _windows)}',
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(setX * k, 10 * k, setX * k, 10 * k),
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 10 * k,
                  runSpacing: 8 * k,
                  children: [
                    statusPill,
                    TapTextButton(
                      label: '刷新状态',
                      icon: TapIcon.refreshCw,
                      color: c.mutedFg,
                      busy: _busy == ServiceAction.status,
                      onPressed: _busy == null ? _readStatus : null,
                    ),
                  ],
                ),
              ),
              SettingSwitch(
                title: '允许局域网访问',
                note: activeLan
                    ? (isRunning ? '其他设备可通过局域网或 Tailscale 访问当前主机' : '已配置对外监听，启动执行内核后生效')
                    : _lanDraftOpen
                    ? '选择监听范围并确认后开启（当前仍为 $currentAddrText）'
                    : '默认关闭，仅当前设备本机可访问',
                value: _lanDraftOpen,
                onChanged: _busy == null && status.allows(ServiceAction.configureListen)
                    ? (next) => _toggleLanSwitch(controller, next, status)
                    : null,
              ),
              if (unavailable || (invalidListen && isRunning)) _unavailableBar(context, controller, status),
              if (_lanDraftOpen && status.allows(ServiceAction.configureListen))
                Padding(
                  padding: EdgeInsets.all(setX * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 12 * k,
                    children: [
                      FieldSet(
                        legend: '监听范围',
                        children: [
                          ChoiceList<String>(
                            label: '监听范围',
                            items: choiceItems,
                            value: selectedMode,
                            onSelect: (mode) {
                              if (_busy != null) return;
                              setState(() {
                                _lanMode = mode;
                                _lanFieldError = null;
                                _pendingLanAddress = null;
                                if (mode == _modeCustom && _customController.text.trim().isEmpty) {
                                  final seedHost = mergedLan.firstOrNull ?? '192.168.1.20';
                                  _customController.text = '$seedHost:$portPreview';
                                }
                              });
                            },
                          ),
                        ],
                      ),
                      if (selectedMode == _modeCustom)
                        LabeledField(
                          label: '自定义监听地址（IPv4:端口）',
                          controller: _customController,
                          placeholder: '192.168.1.20:3001',
                          mono: true,
                          onChanged: (_) => setState(() {
                            _lanFieldError = null;
                            _pendingLanAddress = null;
                          }),
                          onSubmitted: (_) => _requestApplyLan(controller, status),
                        )
                      else
                        LabeledField(
                          label: '监听端口',
                          controller: _portController,
                          placeholder: '3001',
                          mono: true,
                          keyboard: TextInputType.number,
                          maxLength: 5,
                          onChanged: (_) => setState(() {
                            _lanFieldError = null;
                            _pendingLanAddress = null;
                          }),
                          onSubmitted: (_) => _requestApplyLan(controller, status),
                        ),
                      if (_lanFieldError case final fieldErr?) FormError(fieldErr),
                      if (_pendingLanAddress case final target?)
                        _InlineLanConfirmBar(
                          targetAddress: target,
                          busy: _busy == ServiceAction.configureListen,
                          onCancel: () => setState(() => _pendingLanAddress = null),
                          onConfirm: () => _applyListenAddress(controller, target, closingLan: false),
                        )
                      else if (hasChanges)
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 8 * k,
                          runSpacing: 8 * k,
                          children: [
                            TapButton(
                              label: '取消',
                              onPressed: _busy == null ? () => setState(() => _syncLanDraft(status)) : null,
                            ),
                            TapButton(
                              label: activeLan ? '应用监听地址' : '开启局域网访问',
                              primary: true,
                              busy: _busy == ServiceAction.configureListen,
                              onPressed: _busy == null ? () => _requestApplyLan(controller, status) : null,
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (_notice case final notice?)
          Semantics(
            liveRegion: true,
            child: Row(
              spacing: 8 * k,
              children: [
                TapIconView(TapIcon.circleCheck, size: 14, color: c.success),
                Expanded(child: Text(notice, style: settingsNoteStyle(c))),
              ],
            ),
          ),
        if (_error case final err?) FormError(err),
        if (activeLan && isRunning && !unavailable && !invalidListen)
          endpoints.isEmpty
              ? SettingsSection(
                  title: '手机与其他设备一键扫码接入',
                  children: [
                    Padding(
                      padding: EdgeInsets.all(setX * k),
                      child: Text(
                        '当前主机已开启对外监听（${status.address}），但尚未检测到可用的局域网或 Tailscale IPv4 地址。连接网络后点击上方「刷新状态」。',
                        style: settingsNoteStyle(c),
                      ),
                    ),
                  ],
                )
              : PairDevice(
                  autoStart: true,
                  embeddedInCard: true,
                  overrideListenAddress: status.address,
                  overrideLanAddresses: mergedLan,
                ),
        if (isRunning) _RelayAdminSection(key: ValueKey('relay-admin:${controller.local.server.id}')),
      ],
    );
  }

  Widget _unavailableBar(BuildContext context, SettingsController controller, ServiceSnapshot status) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final textColor = mix(c.warning, theme.dark ? 0.85 : 0.72, c.fg, space: MixSpace.oklab);
    final fallbackPort = localListenPortOrDefault(status.address);
    final text = isInvalidLocalListen(status.address)
        ? '当前监听地址（${status.address}）格式无效或不受支持，建议恢复为仅本机或重新选择监听范围。'
        : '当前指定的网卡地址（${status.address}）不在当前主机可用网络中，可恢复为仅本机或改选其他网卡。';
    return Container(
      margin: EdgeInsets.fromLTRB(setX * k, 8 * k, setX * k, 8 * k),
      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: 12 * k),
      decoration: BoxDecoration(
        color: mix(c.warning, theme.dark ? 0.16 : 0.12, c.surface, space: MixSpace.oklab),
        border: Border.all(
          color: mix(c.warning, 0.42, c.border, space: MixSpace.oklab),
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Row(
        spacing: 10 * k,
        children: [
          TapIconView(TapIcon.triangleAlert, size: 15 * k, color: c.warning),
          Expanded(
            child: Text(
              text,
              style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: textColor),
            ),
          ),
          TapButton(
            label: '改为仅本机',
            small: true,
            busy: _busy == ServiceAction.configureListen,
            onPressed: _busy == null
                ? () => _applyListenAddress(controller, '127.0.0.1:$fallbackPort', closingLan: true)
                : null,
          ),
        ],
      ),
    );
  }

  Widget _buildRemoteOrWeb(BuildContext context, SettingsController controller) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final info = controller.localInfo;
    final rawInfo = controller.local.info;
    final listenAddr = (info?.listenAddress ?? rawInfo?.listenAddress ?? '').trim();
    final lanAddrs = _mergedLanAddresses(null, controller);
    final serverAddr = controller.local.server.address.trim();
    final port = listenAddr.isNotEmpty
        ? localListenPortOrDefault(listenAddr)
        : (Uri.tryParse(serverAddr)?.hasPort == true ? Uri.parse(serverAddr).port : 3001);

    final lanEnabled = listenAddr.isNotEmpty
        ? isLocalLanAccessEnabled(listenAddr, running: true)
        : (serverAddr.isNotEmpty && !isLoopbackHost(serverAddr));
    final targets = resolvePairingQrTargets(
      clientServerAddress: serverAddr,
      listenAddress: listenAddr,
      lanAddresses: lanAddrs,
    );
    final statusPill = listenAddr.isNotEmpty
        ? MetricPill(
            text: lanEnabled ? '对外监听 · $listenAddr' : '仅本机 · $listenAddr',
            tone: lanEnabled ? MetricTone.success : MetricTone.neutral,
            dot: true,
          )
        : MetricPill(
            text: serverAddr.isEmpty ? '当前站点连接' : '当前连接 · ${hostOf(serverAddr)}',
            tone: lanEnabled ? MetricTone.success : MetricTone.neutral,
            dot: true,
          );

    return SettingsSections(
      children: [
        SettingAnchor(
          ids: const {'lan-access'},
          child: SettingsSection(
            title: '当前监听状态',
            note: 'Linux 服务实例的监听地址由服务配置中的 TAP_CODE_LISTEN 决定；跨网络或公网环境建议使用 Tailscale Serve 加密接入。',
            children: [
              SettingRow(title: '监听状态', trailing: statusPill),
              FactRow(label: '当前监听', value: listenAddr.isEmpty ? '未上报（以服务配置为准）' : listenAddr, mono: true),
              if (lanAddrs.isNotEmpty)
                FactRow(
                  label: '检测到的网卡地址',
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 6 * k,
                    runSpacing: 6 * k,
                    children: [
                      for (final ip in lanAddrs)
                        MetricPill(
                          text: isTailscaleIpv4(ip) ? 'Tailscale $ip' : '局域网 $ip',
                          tone: isTailscaleIpv4(ip) ? MetricTone.brand : MetricTone.neutral,
                          mono: true,
                          compact: true,
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (!targets.onlyLoopback && (targets.endpoints.isNotEmpty || targets.directBaseUrl != null))
          PairDevice(
            autoStart: true,
            embeddedInCard: true,
            overrideListenAddress: listenAddr,
            overrideLanAddresses: lanAddrs,
          ),
        if (!controller.viewingRelay) _RelayAdminSection(key: ValueKey('relay-admin:${controller.local.server.id}')),
        SettingsSection(
          title: '配置局域网与 Tailscale 访问',
          card: false,
          children: [
            Padding(
              padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 10 * k,
                children: [
                  Text(
                    '1. 局域网开放监听（写入服务环境配置文件后重启 tap-code 服务，仅限可信局域网）：',
                    style: TapText.sans(12.0714, height: 18.5, color: c.fg2),
                  ),
                  CopyBox(text: 'TAP_CODE_LISTEN=0.0.0.0:$port'),
                  SizedBox(height: 2 * k),
                  Text(
                    '2. Tailscale 加密接入（无需开放明文局域网监听，支持跨网安全访问）：',
                    style: TapText.sans(12.0714, height: 18.5, color: c.fg2),
                  ),
                  CopyBox(text: 'tailscale serve --bg http://127.0.0.1:$port'),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// 精簡的行內開啟確認列（帶 0.6 秒防連點保護，不替換整頁）。
class _InlineLanConfirmBar extends StatefulWidget {
  const _InlineLanConfirmBar({
    required this.targetAddress,
    required this.busy,
    required this.onCancel,
    required this.onConfirm,
  });

  final String targetAddress;
  final bool busy;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  State<_InlineLanConfirmBar> createState() => _InlineLanConfirmBarState();
}

class _InlineLanConfirmBarState extends State<_InlineLanConfirmBar> {
  var _armed = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armed = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final textColor = mix(c.warning, theme.dark ? 0.85 : 0.72, c.fg, space: MixSpace.oklab);
    return Container(
      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: 12 * k),
      decoration: BoxDecoration(
        color: mix(c.warning, theme.dark ? 0.14 : 0.09, c.surface, space: MixSpace.oklab),
        border: Border.all(
          color: mix(c.warning, 0.42, c.border, space: MixSpace.oklab),
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: TapIconView(TapIcon.triangleAlert, size: 15 * k, color: c.warning),
              ),
              Expanded(
                child: Text(
                  '即将监听 ${widget.targetAddress}。局域网内以 HTTP 明文传输，离开可信网络前请及时关闭。',
                  style: TapText.sans(12.0714, height: 18.5, color: textColor),
                ),
              ),
            ],
          ),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8 * k,
            runSpacing: 8 * k,
            children: [
              TapButton(label: '取消', small: true, onPressed: widget.busy ? null : widget.onCancel),
              FocusTap(
                onTap: _armed && !widget.busy ? widget.onConfirm : null,
                child: Opacity(
                  opacity: _armed ? 1 : 0.65,
                  child: TapButton(
                    label: '确认开启',
                    small: true,
                    primary: true,
                    busy: widget.busy,
                    onPressed: _armed && !widget.busy ? widget.onConfirm : null,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 直連本機內核時維護「允许通过中转远程管理此内核」（`GET / PUT /api/v1/system/relay-admin`）。
class _RelayAdminSection extends StatefulWidget {
  const _RelayAdminSection({super.key});

  @override
  State<_RelayAdminSection> createState() => _RelayAdminSectionState();
}

class _RelayAdminSectionState extends State<_RelayAdminSection> {
  var _enabled = false;
  var _writable = false;
  var _loaded = false;
  var _busy = false;
  String? _error;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_loaded) {
      _loaded = true;
      final controller = SettingsScope.read(context);
      _enabled = controller.localInfo?.can('relayAdmin') ?? false;
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final controller = SettingsScope.read(context);
    try {
      final res = await controller.localApi.get<Map<String, dynamic>>('/system/relay-admin');
      if (!mounted) return;
      setState(() {
        _enabled = res['enabled'] == true;
        _writable = res['writable'] == true;
        _error = null;
      });
    } catch (_) {
      // 舊版內核尚未提供 /system/relay-admin 時靜默維持唯讀關閉，不干擾局域網頁面其他操作。
    }
  }

  Future<void> _toggle(bool next) async {
    if (_busy || !_writable) return;
    final controller = SettingsScope.read(context);
    final prev = _enabled;
    setState(() {
      _enabled = next;
      _busy = true;
      _error = null;
    });
    try {
      final res = await controller.localApi.put<Map<String, dynamic>>('/system/relay-admin', {'enabled': next});
      controller.loadInfo();
      if (!mounted) return;
      setState(() {
        _enabled = res['enabled'] == true;
        _writable = res['writable'] == true;
        _busy = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _enabled = prev;
        _busy = false;
        _error = error is ApiError ? error.message : '保存设置失败';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingAnchor(
      ids: const {'relay-admin'},
      child: SettingsSection(
        title: '中转远程管理',
        note: '默认关闭。开启后，已添加此内核的其他主机可通过单跳中转远程执行版本更新、重启服务与调整内存保护设置；停止服务与卸载仍仅限直接连接。',
        children: [
          SettingSwitch(
            title: '允许通过中转远程管理此内核',
            note: _enabled ? '已允许受信任的中转主机远程更新与重启此内核' : '仅允许通过中转查看版本与使用会话，不开放远程更新与重启',
            value: _enabled,
            onChanged: _writable && !_busy ? _toggle : null,
          ),
          if (_error != null)
            Padding(
              padding: EdgeInsets.fromLTRB(setX * cssPx(context), 0, setX * cssPx(context), 12 * cssPx(context)),
              child: FormError(_error!),
            ),
        ],
      ),
    );
  }
}
