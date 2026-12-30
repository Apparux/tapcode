// 本機服務面板沿用「服务器」的圖示與列，以及「关于与更新」的版本卡和確認按鈕。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart' show Api, ApiError, Info;
import '../logic/local_service.dart';
import '../logic/servers.dart' show ServerTone;
import '../platform/local_service.dart' show LocalService;
import '../state/hosted_web_lease.dart';
import '../state/servers.dart';
import '../state/service_manager.dart';
import '../state/sign_in.dart';
import '../theme/color_mix.dart' show MixSpace;
import '../theme/theme.dart';
import '../ui/agent_pages.dart' show DocCard;
import '../ui/controls.dart';
import '../ui/cursor_blink.dart';
import '../ui/form.dart' show ChoiceItem, ChoiceList, FieldSet, cssPx;
import '../ui/icon.dart';
import '../ui/sheet.dart';
import 'settings/parts.dart';
import 'settings/qr_code.dart';
import 'settings/server_settings.dart' show ServerIcon;

Future<void> showLocalService(BuildContext context, {ValueChanged<Server>? onConnect, Servers? servers}) =>
    showSheet<void>(
      context,
      title: '本机执行内核',
      builder: (_) => LocalServicePanel(onConnect: onConnect, servers: servers),
    );

class LocalServicePanel extends StatefulWidget {
  const LocalServicePanel({
    super.key,
    this.manager,
    this.onConnect,
    this.servers,
    this.probeBackendId,
    this.embedded = false,
    this.connectAfterInstall,
  });

  final ServiceManager? manager;

  /// 安裝完成後是否直接連線（有 [onConnect] 時）；null 時照平台（Windows 是，Mac 否，見 LocalService.connectsAfterInstall）。
  final bool? connectAfterInstall;
  final bool embedded;
  final ValueChanged<Server>? onConnect;

  /// 已記住的伺服器清單：更改監聽埠且本機執行內核運行中時，核對 `backendId` 後同步更新已保存的本機連接埠號。
  final Servers? servers;

  /// 測試替身：查詢指定位址的 `/api/v1/info` 回傳 `backendId`。
  final Future<String?> Function(String address, String token)? probeBackendId;

  @override
  State<LocalServicePanel> createState() => _LocalServicePanelState();
}

class _LocalServicePanelState extends State<LocalServicePanel> {
  static const _modeWildcard = '0.0.0.0';
  static const _modeCustom = 'custom';

  late final ServiceManager _manager = widget.manager ?? LocalServiceManager();
  bool get _windows => LocalService.windowsHost;
  final _portController = TextEditingController(text: '3001');
  final _customController = TextEditingController();
  final _devRepoController = TextEditingController();
  final _devTokenController = TextEditingController();

  ServiceSnapshot? _status;
  ServiceAction? _busy;
  ServiceAction? _confirm;
  String? _pendingLanAddress;
  String? _error;
  String? _notice;

  /// 遷移到系統服務、移除旧版托管应用的結果（「登录时打开」的提醒），接在 [_notice] 下面。
  String? _result;
  String _installChannel = 'stable';
  bool _devEnabled = false;
  bool _showDevToken = false;
  String? _devFieldError;

  bool _lanDraftOpen = false;
  String _lanMode = _modeWildcard;
  String? _lanFieldError;
  int _qrIndex = 0;
  String? _copiedUrl;
  Timer? _copyTimer;

  // 記下訂閱的那一個，釋放時才取消得到同一個（測試會替換管理物件）。
  final ValueListenable<HostedWebLeaseStatus?> _lease = HostedWebLeaseManager.instance.status;
  HostedWebLeaseStatus? get _leaseStatus => _lease.value;

  void _leaseChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _lease.addListener(_leaseChanged);
    _run(ServiceAction.status);
  }

  @override
  void dispose() {
    _lease.removeListener(_leaseChanged);
    _copyTimer?.cancel();
    _portController.dispose();
    _customController.dispose();
    _devRepoController.dispose();
    _devTokenController.dispose();
    super.dispose();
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
      _qrIndex = 0;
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
    final urls = localLanBrowserUrls(status.address, status.lanAddresses);
    if (_qrIndex >= urls.length) _qrIndex = 0;
  }

  String _label(ServiceAction action) => switch (action) {
    ServiceAction.status => '刷新状态',
    ServiceAction.install => '安装内核',
    ServiceAction.update => '更新内核',
    ServiceAction.start => '启动内核',
    ServiceAction.restart => '重启内核',
    ServiceAction.stop => '停止内核',
    ServiceAction.uninstall => '卸载内核',
    ServiceAction.login => '连接本机执行内核',
    ServiceAction.migrate => '迁移至 LaunchAgent',
    ServiceAction.configureListen => '更新监听地址',
    _ => throw StateError('不支持的本机操作'),
  };

  String _completed(ServiceAction action, {bool? managedUninstall}) => switch (action) {
    ServiceAction.status => '',
    ServiceAction.install => '已安装本机执行内核',
    ServiceAction.update => '已完成版本检查与更新',
    ServiceAction.start => '已启动本机执行内核',
    ServiceAction.restart => '已重启本机执行内核',
    ServiceAction.stop => '已停止本机执行内核',
    ServiceAction.uninstall => localUninstallCompletedText(managedUninstall),
    ServiceAction.login => '',
    ServiceAction.migrate => '已迁移至当前用户的 LaunchAgent',
    ServiceAction.configureListen => '已更新监听地址',
    _ => throw StateError('不支持的本机操作'),
  };

  Future<void> _run(ServiceAction action) async {
    if (_busy != null) return;
    String? devRepoSlug;
    String? devTokenValue;
    if (action == ServiceAction.install && _installChannel == 'dev') {
      final checkedRepo = normalizeDevRepoSlug(_devRepoController.text);
      if (checkedRepo.error != null) {
        setState(() => _devFieldError = checkedRepo.error);
        return;
      }
      devRepoSlug = checkedRepo.slug;
      final tok = _devTokenController.text.trim();
      if (tok.isNotEmpty) devTokenValue = tok;
    }
    final previousManagedUninstall = _status?.managedUninstall;
    setState(() {
      _busy = action;
      _confirm = null;
      _pendingLanAddress = null;
      _devFieldError = null;
      _error = _notice = _result = null;
    });
    var connectNext = false;
    try {
      final status = await _manager.perform(
        action,
        channel: action == ServiceAction.install ? _installChannel : null,
        devRepo: devRepoSlug,
        devToken: devTokenValue,
      );
      // 安裝、啟動、重啟或更新之後，網頁端租約不必等下一次排定的重試。
      if (action != ServiceAction.status) HostedWebLeaseManager.instance.retryNow();
      if (action == ServiceAction.login) {
        final server = await signIn(status.address, status.credential ?? '', register: true, phone: false);
        if (mounted) {
          Navigator.of(context).pop();
          widget.onConnect?.call(server);
        }
        return;
      }
      if (mounted) {
        setState(() {
          _status = status;
          _syncLanDraft(status);
          final result = action == ServiceAction.status ? null : retireNoteText(status.note);
          _notice = action == ServiceAction.status
              ? null
              : action == ServiceAction.update && result != null
              ? localUpdateMigratedText
              : _completed(action, managedUninstall: status.managedUninstall ?? previousManagedUninstall);
          _result = result;
        });
      }
      // Windows 由用戶端自己建登入憑據，裝好就連上；面板會關閉，換成本機執行內核的工作區。
      connectNext =
          action == ServiceAction.install &&
          widget.onConnect != null &&
          (widget.connectAfterInstall ?? LocalService.connectsAfterInstall) &&
          status.allows(ServiceAction.login);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is PlatformException
              ? error.message ?? '操作失败'
              : error is ApiError
              ? error.message
              : action == ServiceAction.login
              ? '无法连接本机执行内核，请确认内核已启动'
              : '无法读取本机执行内核状态',
        );
      }
      if (action != ServiceAction.status) {
        try {
          final status = await _manager.read();
          if (mounted) {
            setState(() {
              _status = status;
              _syncLanDraft(status);
            });
          }
        } catch (_) {}
      }
    } finally {
      if (mounted) setState(() => _busy = null);
    }
    if (connectNext && mounted) await _run(ServiceAction.login);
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

  /// 更改本機執行內核埠號後，對指向舊本機迴環埠的已保存伺服器核對 `backendId`，一致時同步更新手動位址（不誤改 SSH 隧道的遠端伺服器）。
  Future<void> _syncSavedLocalServerPort(Servers servers, {required int oldPort, required int newPort}) async {
    if (oldPort == newPort) return;
    final probe = widget.probeBackendId ?? _defaultProbeBackendId;
    final candidates = servers.list.toList();
    for (final server in candidates) {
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

  Future<void> _applyListenAddress(String targetAddress, {required bool closingLan}) async {
    if (_busy != null) return;
    final previousAddress = _status?.address ?? '';
    final hadPreviousAddress = previousAddress.trim().isNotEmpty;
    final previousPort = localListenPortOrDefault(previousAddress);
    setState(() {
      _busy = ServiceAction.configureListen;
      _confirm = null;
      _pendingLanAddress = null;
      _lanFieldError = null;
      _error = _notice = _result = null;
    });
    try {
      final status = await _manager.perform(ServiceAction.configureListen, address: targetAddress);
      final newPort = localListenPortOrDefault(status.address);
      if (hadPreviousAddress &&
          status.phase == ServicePhase.running &&
          newPort != previousPort &&
          widget.servers != null) {
        try {
          await _syncSavedLocalServerPort(widget.servers!, oldPort: previousPort, newPort: newPort);
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          _status = status;
          _syncLanDraft(status);
          final running = status.phase == ServicePhase.running;
          _notice = closingLan
              ? (running ? '已关闭局域网浏览器访问并重启本机执行内核' : '已关闭局域网浏览器访问')
              : (running ? '已更新监听地址并重启本机执行内核' : '已更新监听地址，启动内核后生效');
        });
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is PlatformException
              ? error.message ?? '更新监听地址失败'
              : error is ApiError
              ? error.message
              : '更新监听地址失败',
        );
      }
      try {
        final status = await _manager.read();
        if (mounted) setState(() => _status = status);
      } catch (_) {}
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  void _toggleLanSwitch(bool next, ServiceSnapshot status) {
    final activeLan = isLocalLanAccessEnabled(status.address, running: status.phase == ServicePhase.running);
    if (next) {
      setState(() {
        _lanDraftOpen = true;
        _lanFieldError = null;
        if (!activeLan) {
          _lanMode = _modeWildcard;
          _portController.text = '${localListenPortOrDefault(status.address)}';
        }
      });
      return;
    }
    if (!activeLan) {
      setState(() => _syncLanDraft(status));
      return;
    }
    final port = localListenPortOrDefault(status.address);
    _applyListenAddress('127.0.0.1:$port', closingLan: true);
  }

  void _requestApplyLan(ServiceSnapshot status) {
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
      setState(() => _syncLanDraft(status));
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
    _applyListenAddress(
      target.formatted,
      closingLan: isLocalLanAccessEnabled(status.address, running: status.phase == ServicePhase.running),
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
    if (_lanMode == _modeCustom && _customController.text.trim() == currentTrimmed) {
      return false;
    }
    final currentNormalized = tryParseLocalListen(currentTrimmed)?.formatted ?? currentTrimmed;
    final draft = _draftCandidateFormatted();
    if (draft == null) return true;
    return draft != currentNormalized;
  }

  Future<void> _copyUrl(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    _copyTimer?.cancel();
    setState(() => _copiedUrl = url);
    _copyTimer = Timer(const Duration(seconds: 2), () {
      if (mounted && _copiedUrl == url) {
        setState(() => _copiedUrl = null);
      }
    });
  }

  void _ask(ServiceAction action) {
    if (_busy == null) setState(() => _confirm = action);
  }

  String _progress(ServiceAction action) => switch (action) {
    ServiceAction.status => '正在读取内核状态…',
    ServiceAction.update => '正在检查并应用更新…',
    ServiceAction.login => '正在连接本机执行内核…',
    ServiceAction.configureListen => '正在应用监听地址…',
    _ => '正在${_label(action)}…',
  };

  Widget _lanWarningBanner(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final textColor = mix(c.warning, theme.dark ? 0.85 : 0.72, c.fg, space: MixSpace.oklab);
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: EdgeInsets.symmetric(vertical: 9 * k, horizontal: 12 * k),
        decoration: BoxDecoration(
          color: mix(c.warning, theme.dark ? 0.16 : 0.12, c.surface, space: MixSpace.oklab),
          border: Border.all(
            color: mix(c.warning, 0.42, c.border, space: MixSpace.oklab),
            width: k,
          ),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Row(
          spacing: 8 * k,
          children: [
            ExcludeSemantics(
              child: TapIconView(TapIcon.triangleAlert, size: 15 * k, color: c.warning),
            ),
            Expanded(
              child: Text(
                localLanActiveBannerText,
                style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: textColor),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _lanUnavailableBanner(BuildContext context, ServiceSnapshot status) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final textColor = mix(c.warning, theme.dark ? 0.85 : 0.72, c.fg, space: MixSpace.oklab);
    final isRunning = status.phase == ServicePhase.running;
    final unicastHost = extractUnicastIpv4Host(status.address);
    final confirmedMissing = status.addressAvailable == false;
    final text = isInvalidLocalListen(status.address)
        ? (isRunning
              ? '无法识别当前监听地址（${status.address}），执行内核可能正在对外监听。'
              : '当前配置的监听地址（${status.address}）格式无效或不受支持，执行内核无法启动。')
        : confirmedMissing
        ? (unicastHost != null
              ? '当前监听的网卡地址（$unicastHost）已不在本机可用网络中，执行内核无法启动。'
              : '当前监听地址（${status.address}）已不在本机可用网络中，执行内核无法启动。')
        : unicastHost != null
        ? '当前监听的网卡地址（$unicastHost）可能已不在本机可用网络中；如无法启动，可改为仅本机或重新选择地址。'
        : '当前监听地址（${status.address}）可能已不在本机可用网络中；如无法启动，可改为仅本机或重新选择地址。';
    final fallbackPort = localListenPortOrDefault(status.address);
    return Semantics(
      liveRegion: true,
      child: Container(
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
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 10 * k,
          children: [
            ExcludeSemantics(
              child: TapIconView(TapIcon.triangleAlert, size: 15 * k, color: c.warning),
            ),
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
              onPressed: _busy == null ? () => _applyListenAddress('127.0.0.1:$fallbackPort', closingLan: true) : null,
            ),
          ],
        ),
      ),
    );
  }

  Widget _summary(BuildContext context, ServiceSnapshot? status, {required bool hideStart}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final label = switch (status) {
      null => _busy == null ? '状态未知' : '正在读取状态',
      ServiceSnapshot(phase: ServicePhase.absent) => '未安装',
      ServiceSnapshot(phase: ServicePhase.running) => '运行中',
      _ => '已停止',
    };
    final primary = switch (status) {
      final s? when s.allows(ServiceAction.install) => ServiceAction.install,
      final s? when !hideStart && s.allows(ServiceAction.start) => ServiceAction.start,
      final s? when s.allows(ServiceAction.login) && widget.onConnect != null => ServiceAction.login,
      _ => null,
    };
    return DocCard(
      gap: 12,
      children: [
        Row(
          spacing: 12 * k,
          children: [
            Container(
              width: 36 * k,
              height: 36 * k,
              alignment: Alignment.center,
              decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
              child: ServerIcon(
                icon: TapIcon.server,
                tone: status?.phase == ServicePhase.running ? ServerTone.online : ServerTone.idle,
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Tap-Code 执行内核',
                    style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: c.fg),
                  ),
                  Text(label, style: settingsNoteStyle(c)),
                ],
              ),
            ),
            TapTextButton(
              label: '刷新状态',
              icon: TapIcon.refreshCw,
              color: c.mutedFg,
              busy: _busy == ServiceAction.status,
              onPressed: _busy == null ? () => _run(ServiceAction.status) : null,
            ),
          ],
        ),
        if (status case ServiceSnapshot(:final phase, :final version, :final address)
            when phase != ServicePhase.absent) ...[
          SizedBox(
            height: k,
            child: ColoredBox(color: c.border),
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 12 * k,
            children: [
              Expanded(child: _detail(c, '内核版本', version.isEmpty ? '—' : version)),
              Expanded(flex: 2, child: _detail(c, '监听地址', address.isEmpty ? '—' : address)),
            ],
          ),
          // 桌面客戶端帶著網頁端時：本機執行內核的網頁端由這個客戶端提供，照實寫出現在有沒有在提供、為什麼沒有。
          if (_leaseStatus case final lease? when phase == ServicePhase.running)
            _detail(c, '网页端', lease.summary, mono: false),
        ],
        if (status case ServiceSnapshot(phase: ServicePhase.absent))
          if (status.allows(ServiceAction.install)) ...[
            FieldSet(
              legend: '安装频道',
              children: [
                SettingsSeg<String>(
                  label: '安装频道',
                  value: !_devEnabled && _installChannel == 'dev' ? 'preview' : _installChannel,
                  options: _devEnabled
                      ? const [('stable', '正式版'), ('preview', '预览版'), ('dev', '开发版')]
                      : const [('stable', '正式版'), ('preview', '预览版')],
                  stretch: true,
                  onChanged: _busy == null
                      ? (value) => setState(() {
                          _installChannel = value;
                          _devFieldError = null;
                        })
                      : null,
                ),
                Text('安装至当前用户，无需管理员权限。', style: settingsNoteStyle(c)),
              ],
            ),
            Container(
              decoration: BoxDecoration(
                color: c.bg,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                border: Border.all(color: c.border, width: k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SettingSwitch(
                    title: '启用开发环境',
                    note: '开启后可从私有仓库安装开发版执行内核',
                    value: _devEnabled,
                    onChanged: _busy == null
                        ? (next) => setState(() {
                            _devEnabled = next;
                            _devFieldError = null;
                            if (!next && _installChannel == 'dev') {
                              _installChannel = 'preview';
                            } else if (next && _installChannel != 'dev') {
                              _installChannel = 'dev';
                            }
                          })
                        : null,
                  ),
                  if (_devEnabled)
                    Padding(
                      padding: EdgeInsets.fromLTRB(setX * k, 4 * k, setX * k, 12 * k),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 10 * k,
                        children: [
                          LabeledField(
                            label: '私有仓库',
                            controller: _devRepoController,
                            placeholder: 'owner/repo 或 https://github.com/owner/repo',
                            mono: true,
                            onChanged: (_) => setState(() => _devFieldError = null),
                          ),
                          _LocalTokenField(
                            controller: _devTokenController,
                            showToken: _showDevToken,
                            onToggleShow: () => setState(() => _showDevToken = !_showDevToken),
                            onChanged: (_) => setState(() => _devFieldError = null),
                          ),
                          Text('令牌仅用于私有仓库开发版，不会发送至公开仓库。', style: settingsNoteStyle(c)),
                          if (_devFieldError case final fieldErr?) FormError(fieldErr),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ] else
            Text('此构建未包含安装程序。请使用发布版客户端。', style: settingsNoteStyle(c)),
        if (primary != null)
          Align(
            alignment: Alignment.centerRight,
            child: TapButton(
              label: _label(primary),
              icon: switch (primary) {
                ServiceAction.install => TapIcon.download,
                ServiceAction.start => TapIcon.play,
                _ => TapIcon.arrowRight,
              },
              primary: true,
              busy: _busy == primary,
              onPressed: _busy == null ? () => _run(primary) : null,
            ),
          ),
      ],
    );
  }

  Widget _lanSection(BuildContext context, ServiceSnapshot status) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final isRunning = status.phase == ServicePhase.running;
    final activeLan = isLocalLanAccessEnabled(status.address, running: isRunning);
    final invalidListen = isInvalidLocalListen(status.address);
    final unavailable = isLocalLanAddressUnavailable(
      status.address,
      status.lanAddresses,
      running: isRunning,
      addressAvailable: status.addressAvailable,
    );
    final urls = !isRunning || unavailable || invalidListen
        ? const <String>[]
        : localLanBrowserUrls(status.address, status.lanAddresses);
    final portPreview = validateLocalListenPort(_portController.text).port ?? localListenPortOrDefault(status.address);
    final choiceItems = <ChoiceItem<String>>[
      ChoiceItem(value: _modeWildcard, title: '所有网卡', note: '0.0.0.0:$portPreview'),
      for (final (idx, ip) in status.lanAddresses.indexed)
        ChoiceItem(
          value: ip,
          title: switch (status.lanInterfaces[ip]) {
            final ifName? when ifName.isNotEmpty => '本机局域网网卡（$ifName）',
            _ => status.lanAddresses.length > 1 ? '本机局域网网卡 ${idx + 1}' : '本机局域网网卡',
          },
          note: '$ip:$portPreview',
        ),
      const ChoiceItem(value: _modeCustom, title: '自定义', note: '手动输入 IPv4:端口'),
    ];
    final validModes = {for (final item in choiceItems) item.value};
    final selectedMode = validModes.contains(_lanMode) ? _lanMode : _modeCustom;
    final hasChanges = _hasLanDraftChanges(status);
    final selectedUrlIndex = urls.isEmpty ? 0 : (_qrIndex < urls.length ? _qrIndex : 0);
    final currentAddrText = status.address.isEmpty ? '127.0.0.1:3001' : status.address;

    return SettingsSection(
      title: '局域网访问',
      note: localLanFirewallNote(windows: _windows),
      children: [
        SettingSwitch(
          title: '允许局域网浏览器访问',
          note: activeLan
              ? (isRunning ? '当前监听 ${status.address}' : '已配置监听 ${status.address}（内核已停止）')
              : _lanDraftOpen
              ? '尚未开启，选择监听地址并确认后生效（当前仍为 $currentAddrText）'
              : '默认关闭，仅本机可访问（$currentAddrText）',
          value: _lanDraftOpen,
          onChanged: _busy == null ? (next) => _toggleLanSwitch(next, status) : null,
        ),
        if (activeLan && !unavailable)
          Padding(
            padding: EdgeInsets.all(setX * k),
            child: !isRunning
                ? Text('执行内核已停止，启动内核后方可通过局域网访问。', style: settingsNoteStyle(c))
                : urls.isEmpty
                ? Text(
                    invalidListen
                        ? '无法识别当前监听地址（${status.address}），无法生成局域网访问地址。建议改为仅本机或在下方重新选择监听地址。'
                        : isEphemeralPortLocalListen(status.address)
                        ? '配置文件中的监听端口为 0（由系统随机分配端口），无法生成固定访问地址。建议改为仅本机或在下方指定明确端口。'
                        : isManualIpv6LocalListen(status.address)
                        ? '配置文件中的监听地址为 IPv6（${status.address}）。如需显示局域网 IPv4 访问地址与二维码，请在下方改选 IPv4 监听方式。'
                        : '当前未检测到局域网 IPv4 地址，请连接局域网后点击上方「刷新状态」。',
                    style: settingsNoteStyle(c),
                  )
                : Wrap(
                    spacing: 16 * k,
                    runSpacing: 14 * k,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      QrCodeView(
                        text: urls[selectedUrlIndex],
                        size: 136,
                        label: '局域网浏览器访问二维码：${urls[selectedUrlIndex]}',
                      ),
                      ConstrainedBox(
                        constraints: BoxConstraints(minWidth: 180 * k, maxWidth: 340 * k),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 8 * k,
                          children: [
                            Text(
                              '手机浏览器访问地址',
                              style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w600, color: c.fg),
                            ),
                            for (final (idx, url) in urls.indexed)
                              Row(
                                spacing: 8 * k,
                                children: [
                                  Expanded(
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: urls.length > 1 ? () => setState(() => _qrIndex = idx) : null,
                                      child: Text(
                                        url,
                                        style: TapText.mono(
                                          11.6071,
                                          color: urls.length > 1 && idx == selectedUrlIndex ? c.brand : c.fg,
                                        ),
                                      ),
                                    ),
                                  ),
                                  TapButton(
                                    small: true,
                                    icon: _copiedUrl == url ? TapIcon.check : TapIcon.copy,
                                    iconSize: 14 * k,
                                    label: _copiedUrl == url ? '已复制' : '复制',
                                    onPressed: () => _copyUrl(url),
                                  ),
                                ],
                              ),
                            Text('手机与本机连接同一局域网后，可扫码或复制地址在浏览器打开。', style: settingsNoteStyle(c)),
                          ],
                        ),
                      ),
                    ],
                  ),
          ),
        if (_lanDraftOpen)
          Padding(
            padding: EdgeInsets.all(setX * k),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12 * k,
              children: [
                FieldSet(
                  legend: '监听地址',
                  children: [
                    ChoiceList<String>(
                      label: '监听地址范围',
                      items: choiceItems,
                      value: selectedMode,
                      onSelect: (mode) {
                        if (_busy != null) return;
                        setState(() {
                          _lanMode = mode;
                          _lanFieldError = null;
                          if (mode == _modeCustom && _customController.text.trim().isEmpty) {
                            final seedHost = status.lanAddresses.firstOrNull ?? '192.168.1.20';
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
                    onChanged: (_) => setState(() => _lanFieldError = null),
                    onSubmitted: (_) => _requestApplyLan(status),
                  )
                else
                  LabeledField(
                    label: '监听端口',
                    controller: _portController,
                    placeholder: '3001',
                    mono: true,
                    keyboard: TextInputType.number,
                    maxLength: 5,
                    onChanged: (_) => setState(() => _lanFieldError = null),
                    onSubmitted: (_) => _requestApplyLan(status),
                  ),
                if (_lanFieldError case final fieldError?) FormError(fieldError),
                if (hasChanges)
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
                        onPressed: _busy == null ? () => _requestApplyLan(status) : null,
                      ),
                    ],
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _lanConfirmation(BuildContext context, String targetAddress) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final port = localListenPortOrDefault(targetAddress);
    final points = localLanRiskPoints(port, windows: _windows);
    return DocCard(
      gap: 12,
      children: [
        Row(
          spacing: 10 * k,
          children: [
            TapIconView(TapIcon.triangleAlert, size: 18, color: c.warning),
            Expanded(
              child: Text(
                '确认开启局域网浏览器访问',
                style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: c.fg),
              ),
            ),
          ],
        ),
        Container(
          padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: 10 * k),
          decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
          child: Row(
            spacing: 8 * k,
            children: [
              Text('即将监听', style: settingsNoteStyle(c)),
              Expanded(
                child: Text(targetAddress, style: TapText.mono(11.6071, color: c.fg)),
              ),
            ],
          ),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            for (final point in points)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 8 * k,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: 7 * k),
                    child: Container(
                      width: 4 * k,
                      height: 4 * k,
                      decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                    ),
                  ),
                  Expanded(
                    child: Text(point, style: TapText.sans(12.0714, height: 19.3143, color: c.fg2)),
                  ),
                ],
              ),
          ],
        ),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            TapButton(label: '取消', onPressed: () => setState(() => _pendingLanAddress = null)),
            TapButton(
              label: '确认开启',
              primary: true,
              onPressed: () => _applyListenAddress(targetAddress, closingLan: false),
            ),
          ],
        ),
      ],
    );
  }

  /// [mono] 為 false 時值是一句說明（例如網頁端的狀態），用一般字型。
  Widget _detail(TapColors c, String label, String value, {bool mono = true}) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 2,
    children: [
      Text(label, style: settingsNoteStyle(c)),
      Text(
        value,
        style: mono ? TapText.mono(11.1429, color: c.fg2) : TapText.sans(11.1429, height: 17.2714, color: c.fg2),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    ],
  );

  Widget _feedback(BuildContext context, {required String text, required bool busy}) {
    final c = TapTheme.colorsOf(context);
    return Semantics(
      liveRegion: true,
      child: Row(
        spacing: 8 * cssPx(context),
        children: [
          ExcludeSemantics(
            child: busy
                ? Spinner(size: 14, color: c.mutedFg)
                : TapIconView(TapIcon.circleCheck, size: 14, color: c.success),
          ),
          Expanded(child: Text(text, style: settingsNoteStyle(c))),
        ],
      ),
    );
  }

  /// 遷移結果（[_result]）：一行一則，有沒做成的時用提醒的顏色；要使用者自己做的事（「登录时打开」）寫在裡面。
  Widget _resultNote(BuildContext context, String text) {
    final c = TapTheme.colorsOf(context);
    final failed = retireNoteFailed(text);
    return Semantics(
      liveRegion: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * cssPx(context),
        children: [
          ExcludeSemantics(
            child: Padding(
              padding: EdgeInsets.only(top: 2 * cssPx(context)),
              child: TapIconView(
                failed ? TapIcon.circleAlert : TapIcon.info,
                size: 14,
                color: failed ? c.warning : c.mutedFg,
              ),
            ),
          ),
          Expanded(child: Text(text, style: settingsNoteStyle(c))),
        ],
      ),
    );
  }

  Widget _action(ServiceAction action, TapIcon icon, String note) =>
      SettingsEntry(icon: icon, title: _label(action), meta: [note], onTap: _busy == null ? () => _ask(action) : null);

  Widget _confirmation(BuildContext context, ServiceAction action) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final (verb, icon, text, danger) = switch (action) {
      ServiceAction.update => (
        '更新',
        TapIcon.download,
        // 還由旧版托管应用代管：有新版本時部署腳本先遷移再換版本（scripts/tap-code.sh 的 migrate_before_apply）。
        _status?.serviceMode == 'app' ? localUpdateMigrateText : '将从当前更新频道下载并应用新版本。执行内核可能重启，客户端本身不会被替换。',
        false,
      ),
      ServiceAction.migrate => (
        '迁移',
        TapIcon.server,
        '将由旧版托管应用管理的执行内核迁移到当前用户的 LaunchAgent。执行内核会短暂重启；设置、数据与受保管程序托管的会话会保留。完成后旧版托管应用移至废纸篓，其访问凭据与应用数据一并清除。',
        false,
      ),
      ServiceAction.restart => ('重启', TapIcon.rotateCw, '重启期间连接会暂时中断。受保管程序管理的会话继续运行。', false),
      ServiceAction.stop => ('停止', TapIcon.powerOff, '停止后将暂时无法连接本机执行内核。已安装的版本、数据及受保管程序管理的会话会保留。', true),
      ServiceAction.uninstall => ('卸载', TapIcon.trash2, localUninstallConfirmText(_status?.managedUninstall), true),
      _ => throw StateError('此操作不需要确认'),
    };
    return DocCard(
      gap: 12,
      children: [
        Row(
          spacing: 10 * k,
          children: [
            TapIconView(icon, size: 18, color: danger ? c.destructive : c.mutedFg),
            Expanded(
              child: Text(
                '确认${_label(action)}',
                style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: c.fg),
              ),
            ),
          ],
        ),
        CredLead(text),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            TapButton(label: '取消', onPressed: () => setState(() => _confirm = null)),
            if (danger)
              ArmedDangerButton(label: '确认$verb', icon: icon, onPressed: () => _run(action))
            else
              TapButton(label: '确认$verb', primary: true, onPressed: () => _run(action)),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final status = _status;
    final busy = _busy;
    final isRunning = status?.phase == ServicePhase.running;
    final activeLan =
        status != null &&
        status.phase != ServicePhase.absent &&
        isLocalLanAccessEnabled(status.address, running: isRunning);
    final invalidListen = status != null && status.phase != ServicePhase.absent && isInvalidLocalListen(status.address);
    final unavailableLan =
        status != null &&
        status.phase != ServicePhase.absent &&
        isLocalLanAddressUnavailable(
          status.address,
          status.lanAddresses,
          running: isRunning,
          addressAvailable: status.addressAvailable,
        );
    final hideStart =
        status != null &&
        status.phase != ServicePhase.absent &&
        shouldHideLocalServiceStart(
          status.address,
          status.lanAddresses,
          running: isRunning,
          addressAvailable: status.addressAvailable,
        );
    final body = switch ((_pendingLanAddress, _confirm)) {
      (final targetAddress?, _) => _lanConfirmation(context, targetAddress),
      (null, final action?) => _confirmation(context, action),
      (null, null) => SettingsSections(
        children: [
          _summary(context, status, hideStart: hideStart),
          if (activeLan && isRunning) _lanWarningBanner(context),
          if (unavailableLan || (invalidListen && isRunning)) _lanUnavailableBanner(context, status),
          if (busy != null && busy != ServiceAction.status) _feedback(context, text: _progress(busy), busy: true),
          if (_notice case final notice?) _feedback(context, text: notice, busy: false),
          if (_result case final result?) _resultNote(context, result),
          if (_error case final error?) FormError(error),
          if (status != null && status.phase != ServicePhase.absent) ...[
            if (status.allows(ServiceAction.configureListen)) _lanSection(context, status),
            SettingsSection(
              title: '维护',
              children: [
                if (status.allows(ServiceAction.migrate)) _action(ServiceAction.migrate, TapIcon.server, '替换旧版托管应用'),
                if (status.allows(ServiceAction.update)) _action(ServiceAction.update, TapIcon.download, '使用当前更新频道'),
                if (status.allows(ServiceAction.restart)) _action(ServiceAction.restart, TapIcon.rotateCw, '暂时断开并重新启动'),
              ],
            ),
            SettingsSection(
              title: '停止与卸载',
              children: [
                if (status.allows(ServiceAction.stop)) _action(ServiceAction.stop, TapIcon.powerOff, '保留安装与数据'),
                if (status.allows(ServiceAction.uninstall))
                  _action(ServiceAction.uninstall, TapIcon.trash2, localUninstallEntryNote(status.managedUninstall)),
              ],
            ),
          ],
        ],
      ),
    };
    if (widget.embedded) return body;
    return SingleChildScrollView(
      key: ValueKey((_pendingLanAddress, _confirm)),
      padding: EdgeInsets.all(20 * k),
      child: body,
    );
  }
}

class _LocalTokenField extends StatefulWidget {
  const _LocalTokenField({
    required this.controller,
    required this.showToken,
    required this.onToggleShow,
    this.onChanged,
  });

  final TextEditingController controller;
  final bool showToken;
  final VoidCallback onToggleShow;
  final ValueChanged<String>? onChanged;

  @override
  State<_LocalTokenField> createState() => _LocalTokenFieldState();
}

class _LocalTokenFieldState extends State<_LocalTokenField> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = _focus.hasFocus;
    return Semantics(
      label: 'GitHub 访问令牌',
      textField: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          ExcludeSemantics(
            child: Text(
              'GitHub 访问令牌',
              style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
            ),
          ),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _focus.requestFocus,
            child: AnimatedContainer(
              duration: TapMotion.fast,
              constraints: BoxConstraints(minHeight: 38 * k),
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
              decoration: BoxDecoration(
                color: c.surface,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
                boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * k)],
              ),
              child: Row(
                spacing: 6 * k,
                children: [
                  Expanded(
                    child: CupertinoTextField(
                      cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                      controller: widget.controller,
                      focusNode: _focus,
                      obscureText: !widget.showToken,
                      onChanged: widget.onChanged,
                      decoration: null,
                      padding: EdgeInsets.zero,
                      style: TapText.mono(12.5357, height: 18.5, color: c.fg),
                      placeholder: '请输入具备 Releases 读取权限的令牌',
                      placeholderStyle: TapText.sans(12.0714, height: 18.5, color: c.mutedFg),
                      cursorColor: c.brand,
                      autocorrect: false,
                      enableSuggestions: false,
                      textCapitalization: TextCapitalization.none,
                    ),
                  ),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: widget.onToggleShow,
                    child: Semantics(
                      button: true,
                      label: widget.showToken ? '隐藏访问令牌' : '显示访问令牌',
                      child: Padding(
                        padding: EdgeInsets.all(4 * k),
                        child: TapIconView(
                          widget.showToken ? TapIcon.eyeOff : TapIcon.eye,
                          size: 14 * k,
                          color: c.mutedFg,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
