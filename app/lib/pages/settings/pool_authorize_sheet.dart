// 本地项目的远程执行授权面板（侧栏项目菜单「远程执行授权…」与新会话「执行位置」共用）。
// 以本地项目为中心：直接列出本机已添加的远程执行内核，通过反向同步通道一键授权或单独撤销，无需切换主内核或手动复制本机网址。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart' show Project;
import '../../logic/pool.dart';
import '../../logic/servers.dart';
import '../../state/servers.dart' show Server;
import '../../state/workspace.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show Disclosure, cssPx;
import '../../ui/icon.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import '../../ui/sheet.dart' show showSheet;
import '../../ui/ui_scale.dart';
import 'parts.dart';
import 'pool_detail.dart' show showPoolConflictSheet;
import 'pool_invite.dart' show PoolOutboundConnect, bridgeDirectServerToLocalRelay, normalizePoolServerUrl;
import 'pool_parts.dart';

/// 打开指定本地项目的远程执行授权面板；关闭时返回最新的 [PoolShare]（尚未建立共享时返回 null）。
/// [focusServerId]（新会话选了尚未授权的远程内核）：底部一个「授权并继续」，授权成功就关闭面板。
Future<PoolShare?> showPoolAuthorizeSheet(
  BuildContext context, {
  required Workspace workspace,
  required Project project,
  String? focusServerId,
  VoidCallback? onChanged,
}) async {
  final mobile = UiScale.mobileOf(context);
  var latestHolder = <PoolShare?>[null];
  final popped = await showSheet<PoolShare?>(
    context,
    title: '远程执行授权',
    width: 520,
    height: mobile ? null : 640,
    builder: (_) => PoolAuthorizeSheet(
      workspace: workspace,
      project: project,
      focusServerId: focusServerId,
      onShareUpdated: (share) {
        latestHolder = [share];
        onChanged?.call();
      },
    ),
  );
  return popped ?? latestHolder.first;
}

class _AuthorizeTarget {
  const _AuthorizeTarget({
    required this.key,
    required this.grantTarget,
    required this.name,
    this.serverId,
    this.backendId,
    this.remote,
    this.directServer,
    this.peer,
    required this.online,
    required this.idleSleeping,
    required this.supportsReverse,
    required this.legacyPeerReady,
    required this.authorized,
    this.isLegacyInbound = false,
  });

  final String key;
  final String grantTarget;
  final String name;
  final String? serverId;
  final String? backendId;
  final RemoteServer? remote;

  /// 此設備已保存但尚未加入本機中轉清單的直連伺服器（點擊「连接并授权」時自動橋接並授權）。
  final Server? directServer;
  final PoolPeer? peer;
  final bool online;
  final bool idleSleeping;
  final bool supportsReverse;
  final bool legacyPeerReady;
  final bool authorized;
  final bool isLegacyInbound;

  bool get isSavedDirectOnly => directServer != null && remote == null;
  bool get canGrant => isSavedDirectOnly || supportsReverse || legacyPeerReady;
}

class PoolAuthorizeSheet extends StatefulWidget {
  const PoolAuthorizeSheet({
    super.key,
    required this.workspace,
    required this.project,
    this.focusServerId,
    this.onShareUpdated,
    this.directApiBuilder,
  });

  final Workspace workspace;
  final Project project;
  final String? focusServerId;
  final ValueChanged<PoolShare?>? onShareUpdated;
  final Api Function(Server direct)? directApiBuilder;

  @override
  State<PoolAuthorizeSheet> createState() => _PoolAuthorizeSheetState();
}

class _PoolAuthorizeSheetState extends State<PoolAuthorizeSheet> {
  var _loading = true;
  String? _loadError;
  PoolShare? _share;
  List<RemoteServer> _servers = const [];
  List<PoolPeer> _peers = const [];

  // 尚未建立共享时的预扫描与排除设置
  var _useGitignore = true;
  final _selectedPresets = Set<String>.of(poolExcludePresets);
  final _customExcludes = TextEditingController();
  var _excludesOpen = false;
  var _previewing = false;
  PoolPreview? _preview;
  String? _previewError;
  var _previewGen = 0;
  var _sensitiveAck = false;

  /// 目前的預覽是照哪一組規則掃描的（[_excludesKey]）；規則改了就不能再拿這份預覽授權。
  String? _previewedKey;
  var _staleShown = false;

  // 行内授权／撤销与新增连接状态
  String? _busyTarget;
  String? _confirmRevokeKey;
  var _addingServer = false;
  var _legacyInboundOpen = false;
  String? _banner;
  var _bannerTone = MetricTone.success;
  String? _actionError;

  ServerSpace? get _local => widget.workspace.hostSpace;

  @override
  void initState() {
    super.initState();
    _local?.listen(_onPoolEvent);
    _customExcludes.addListener(_onCustomExcludesChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    _local?.unlisten(_onPoolEvent);
    _customExcludes.removeListener(_onCustomExcludesChanged);
    _customExcludes.dispose();
    super.dispose();
  }

  void _onPoolEvent(Map<String, dynamic> message) {
    final event = PoolEvent.fromMessage(message);
    if (event != null && event.affectsShares) {
      unawaited(_load(silent: true));
    }
  }

  ({List<String> rules, String? error}) get _excludes =>
      combinePoolExcludes(presets: _selectedPresets, customText: _customExcludes.text);

  String? get _excludesKey {
    final ex = _excludes;
    return ex.error != null ? null : '$_useGitignore\n${ex.rules.join('\n')}';
  }

  /// 排除規則在掃描之後改過：舊的檔案數與疑似敏感檔清單不代表現在的範圍，要重新掃描才能授權。
  bool get _previewStale => _preview != null && !_previewing && _previewedKey != _excludesKey;

  void _onCustomExcludesChanged() {
    final stale = _previewStale;
    if (_actionError == null && stale == _staleShown && !(stale && _sensitiveAck)) return;
    setState(() {
      _actionError = null;
      _staleShown = stale;
      // 敏感檔的確認只對當次掃描有效。
      if (stale) _sensitiveAck = false;
    });
  }

  Future<void> _load({bool silent = false}) async {
    final local = _local;
    if (local == null) {
      setState(() {
        _loading = false;
        _loadError = '未连接到本机执行内核';
      });
      return;
    }
    if (!silent) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final poolApi = PoolApi(local.api);
      final results = await Future.wait<Object?>([
        poolApi.listShares(),
        poolApi.listPeers().catchError((_) => _peers),
        local.api
            .get<List<dynamic>>('/servers')
            .then(
              (raw) => [
                for (final item in raw)
                  if (item is Map && item['state'] != 'pairing') RemoteServer.fromJson(item.cast<String, dynamic>()),
              ],
            )
            .catchError(
              (_) => [
                for (final space in widget.workspace.relays)
                  if (space.remote != null && space.remote!.state != 'pairing') space.remote!,
              ],
            ),
      ]);
      if (!mounted) return;
      final sharesList = results[0]! as PoolSharesList;
      final peers = results[1]! as List<PoolPeer>;
      final servers = results[2]! as List<RemoteServer>;
      final matched = findPoolShareForPath(sharesList.shares, widget.project.path);
      final wasNull = _share == null;
      setState(() {
        _share = matched;
        _peers = peers;
        _servers = servers;
        _loading = false;
        _loadError = null;
      });
      widget.onShareUpdated?.call(matched);
      if (matched == null && (wasNull || _preview == null) && !_previewing) {
        unawaited(_runPreview());
      }
    } catch (err) {
      if (!mounted) return;
      if (!silent) {
        setState(() {
          _loading = false;
          _loadError = err is ApiError ? err.message : '$err';
        });
      }
    }
  }

  Future<void> _runPreview() async {
    final local = _local;
    if (local == null) return;
    final gen = ++_previewGen;
    final ex = _excludes;
    if (ex.error != null) {
      setState(() {
        _previewing = false;
        _previewError = ex.error;
      });
      return;
    }
    final key = _excludesKey;
    final useGitignore = _useGitignore;
    setState(() {
      _previewing = true;
      _previewError = null;
      _sensitiveAck = false;
    });
    try {
      final result = await PoolApi(local.api)
          .previewShare(path: widget.project.path, excludes: ex.rules, useGitignore: useGitignore);
      if (!mounted || gen != _previewGen) return;
      setState(() {
        _previewing = false;
        _preview = result;
        _previewedKey = key;
        _staleShown = _previewStale;
      });
    } catch (err) {
      if (!mounted || gen != _previewGen) return;
      setState(() {
        _previewing = false;
        _previewError = err is ApiError ? err.message : '$err';
      });
    }
  }

  void _excludeSensitiveAndRescan() {
    final sensitive = _preview?.sensitive ?? const [];
    if (sensitive.isEmpty || _previewing) return;
    final lines = _customExcludes.text.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    final seen = {..._selectedPresets, ...lines};
    for (final path in sensitive) {
      if (seen.add(path)) lines.add(path);
    }
    _customExcludes.text = lines.join('\n');
    unawaited(_runPreview());
  }

  List<_AuthorizeTarget> _buildTargets() {
    final targets = <_AuthorizeTarget>[];
    final coveredBackendIds = <String>{};
    final share = _share;

    for (final remote in _servers) {
      PoolPeer? matchedPeer;
      for (final p in _peers) {
        if (p.serverId == remote.id || (remote.backendId != null && p.backendId == remote.backendId)) {
          matchedPeer = p;
          break;
        }
      }
      final backendId = remote.backendId ?? matchedPeer?.backendId;
      if (backendId != null && backendId.isNotEmpty) {
        coveredBackendIds.add(backendId);
      }
      final relaySpace = widget.workspace.spaceForServer(remote.id);
      final supportsReverse =
          remote.kernelPoolReverse ||
          (matchedPeer?.reverseCapable ?? false) ||
          relaySpace?.capabilities['kernelPoolReverse'] == true;
      final idle = isIdleDisconnected(remote);
      final online =
          remote.state == 'online' ||
          ((matchedPeer?.connected ?? false) && remote.state != 'offline' && remote.state != 'unauthorized');
      final authorized = isServerAuthorizedOnShare(share, serverId: remote.id, backendId: backendId, peers: _peers);
      targets.add(
        _AuthorizeTarget(
          key: 'srv:${remote.id}',
          grantTarget: remote.id,
          name: remote.name.isNotEmpty ? remote.name : (remote.remoteName ?? remote.id),
          serverId: remote.id,
          backendId: backendId,
          remote: remote,
          peer: matchedPeer,
          online: online,
          idleSleeping: idle,
          supportsReverse: supportsReverse,
          legacyPeerReady: matchedPeer != null && matchedPeer.deviceValid,
          authorized: authorized,
        ),
      );
    }

    final coveredUrls = <String>{
      for (final remote in _servers)
        if (remote.url.trim().isNotEmpty) normalizePoolServerUrl(remote.url),
    };
    final activeDirectId = widget.workspace.servers.active?.id;
    final localBackendId = _local?.info?.backendId;
    for (final direct in widget.workspace.servers.list) {
      if (direct.id == activeDirectId || direct.id == localBackendId || direct.usesBridgedRoute) continue;
      if (coveredBackendIds.contains(direct.id)) continue;
      final addr = direct.address.trim();
      if (addr.isEmpty || isLoopbackAddress(addr)) continue;
      final norm = normalizePoolServerUrl(addr);
      if (!coveredUrls.add(norm)) continue;
      coveredBackendIds.add(direct.id);
      final authorized = share != null && share.peers.contains(direct.id);
      targets.add(
        _AuthorizeTarget(
          key: 'direct:${direct.id}',
          grantTarget: direct.id,
          name: direct.name.isNotEmpty ? direct.name : direct.displayAddress,
          backendId: direct.id,
          directServer: direct,
          online: true,
          idleSleeping: false,
          supportsReverse: true,
          legacyPeerReady: false,
          authorized: authorized,
        ),
      );
    }

    // 仅当此项目【已经授权】过某台旧式 B -> A 被动连入的内核时，才在主列表中保留该项以便撤销；
    // 未授权的旧式被动连入内核（其他机器连过来的记录）不混入主列表，避免误导用户以为反向连接。
    for (final peer in _peers) {
      if (peer.backendId.isEmpty || coveredBackendIds.contains(peer.backendId)) continue;
      if (peer.serverId != null) continue;
      final authorized = share != null && share.peers.contains(peer.backendId);
      if (!authorized) continue;
      targets.add(
        _AuthorizeTarget(
          key: 'peer:${peer.backendId}',
          grantTarget: peer.backendId,
          name: peer.name.isNotEmpty ? peer.name : peer.backendId,
          backendId: peer.backendId,
          peer: peer,
          online: peer.connected && peer.deviceValid,
          idleSleeping: false,
          supportsReverse: peer.reverseCapable,
          legacyPeerReady: peer.deviceValid,
          authorized: true,
          isLegacyInbound: true,
        ),
      );
    }

    if (share != null) {
      for (final rawId in share.peers) {
        if (coveredBackendIds.contains(rawId) || targets.any((t) => t.backendId == rawId || t.serverId == rawId)) {
          continue;
        }
        targets.add(
          _AuthorizeTarget(
            key: 'raw:$rawId',
            grantTarget: rawId,
            name: rawId.length > 10 ? rawId.substring(0, 8) : rawId,
            backendId: rawId,
            online: false,
            idleSleeping: false,
            supportsReverse: false,
            legacyPeerReady: false,
            authorized: true,
          ),
        );
      }
    }

    final focus = widget.focusServerId;
    if (focus != null && focus.isNotEmpty) {
      targets.sort((a, b) {
        final af = a.serverId == focus ? 0 : 1;
        final bf = b.serverId == focus ? 0 : 1;
        return af.compareTo(bf);
      });
    }
    return targets;
  }

  /// [thenClose]：底部的「授权并继续」，授權成功就關閉面板、回到新會話。
  Future<void> _grant(_AuthorizeTarget target, {bool thenClose = false}) async {
    final local = _local;
    if (local == null || _busyTarget != null) return;
    final share = _share;
    final List<String> excludes;
    final bool useGitignore;
    if (share == null) {
      final ex = _excludes;
      if (ex.error != null) {
        setState(() => _actionError = ex.error);
        return;
      }
      if (_preview == null || _previewing) {
        setState(() => _actionError = '请等待扫描完成后再授权');
        return;
      }
      if (_previewStale) {
        setState(() => _actionError = '排除规则已更改，请重新扫描后再授权');
        return;
      }
      if (_preview!.sensitive.isNotEmpty && !_sensitiveAck) {
        setState(() => _actionError = '请先确认疑似敏感文件可纳入远程同步');
        return;
      }
      excludes = ex.rules;
      useGitignore = _useGitignore;
    } else {
      excludes = share.excludes;
      useGitignore = share.useGitignore;
    }
    setState(() {
      _busyTarget = target.key;
      _actionError = null;
      _banner = null;
    });
    try {
      var grantId = target.grantTarget;
      if (target.directServer != null && target.remote == null) {
        final bridged = await bridgeDirectServerToLocalRelay(
          localApi: local.api,
          direct: target.directServer!,
          workspace: widget.workspace,
          directApiBuilder: widget.directApiBuilder,
        );
        grantId = bridged.id;
      } else if (target.serverId != null && target.idleSleeping) {
        unawaited(widget.workspace.wakeRelayIfIdle(target.serverId!));
      }
      final updated = await PoolApi(local.api).authorizeShare(
        path: widget.project.path,
        name: share?.name ?? widget.project.name,
        excludes: excludes,
        useGitignore: useGitignore,
        grant: [grantId],
      );
      if (!mounted) return;
      if (thenClose) {
        widget.onShareUpdated?.call(updated);
        Navigator.of(context).pop(updated);
        return;
      }
      setState(() {
        _share = updated;
        _busyTarget = null;
        _confirmRevokeKey = null;
        _banner = target.isSavedDirectOnly ? '已连接「${target.name}」并授权远程执行此项目' : '已授权「${target.name}」远程执行此项目';
        _bannerTone = MetricTone.success;
      });
      widget.onShareUpdated?.call(updated);
      if (target.isSavedDirectOnly) {
        unawaited(_load(silent: true));
      }
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _busyTarget = null;
        _actionError = switch (err) {
          FormatException(:final message) => message,
          ApiError(:final message) => message,
          _ => '$err',
        };
      });
    }
  }

  Future<void> _revoke(_AuthorizeTarget target) async {
    final local = _local;
    final share = _share;
    if (local == null || share == null || _busyTarget != null) return;
    final revokeKey = (target.backendId != null && share.peers.contains(target.backendId))
        ? target.backendId!
        : target.grantTarget;
    setState(() {
      _busyTarget = target.key;
      _actionError = null;
      _banner = null;
    });
    try {
      final updated = await PoolApi(local.api).revokeShareGrant(share.id, revokeKey);
      if (!mounted) return;
      setState(() {
        _share = updated;
        _busyTarget = null;
        _confirmRevokeKey = null;
        _banner = '已撤销「${target.name}」对此项目的访问授权';
        _bannerTone = MetricTone.neutral;
      });
      widget.onShareUpdated?.call(updated);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _busyTarget = null;
        _actionError = err is ApiError ? err.message : '$err';
      });
    }
  }

  void _openConflict() {
    final local = _local;
    final share = _share;
    final txId = share?.blockedTx;
    if (local == null || share == null || txId == null || txId.isEmpty) return;
    final peersById = {for (final p in _peers) p.backendId: p};
    unawaited(
      showPoolConflictSheet(
        context,
        api: local.api,
        space: local,
        shareId: share.id,
        shareName: share.name,
        txId: txId,
        peersById: peersById,
        onResolved: (msg) {
          if (!mounted) return;
          setState(() {
            _banner = msg;
            _bannerTone = MetricTone.success;
          });
          unawaited(_load(silent: true));
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final bottomInset = mobile
        ? math.max(MediaQuery.paddingOf(context).bottom, MediaQuery.viewInsetsOf(context).bottom)
        : 0.0;
    final share = _share;
    final targets = _buildTargets();
    final preview = _preview;
    final hasSensitive = share == null && (preview?.sensitive.isNotEmpty ?? false);
    final previewReady =
        share != null ||
        (preview != null &&
            !_previewing &&
            _previewError == null &&
            !_previewStale &&
            (!hasSensitive || _sensitiveAck));
    final focus = widget.focusServerId;
    final focused = focus == null ? null : targets.where((t) => t.serverId == focus).firstOrNull;
    final focusAuthorized = focused?.authorized ?? false;
    // 從新會話選了尚未授權的遠端：底部一個按鈕授權並回去，那一列不另放「授权」。
    final oneStep = !_loading && _loadError == null && focused != null && !focused.authorized && focused.canGrant
        ? focused
        : null;
    final waiting = oneStep == null || previewReady || _previewError != null
        ? null
        : _previewing || preview == null
        ? '正在扫描项目目录…'
        : _previewStale
        ? '排除规则已更改，请重新扫描。'
        : '请先确认疑似敏感文件。';

    return Column(
      children: [
        Semantics(
          container: true,
          child: Container(
            width: double.infinity,
            padding: EdgeInsets.symmetric(horizontal: 18 * k, vertical: 12 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border(
                bottom: BorderSide(color: c.border, width: k),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4 * k,
              children: [
                Row(
                  spacing: 8 * k,
                  children: [
                    TapIconView(TapIcon.folder, size: 15 * k, color: c.brand),
                    Expanded(
                      child: Text(
                        '本地项目：${widget.project.name}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(13.0, height: 19.5, weight: FontWeight.w600, color: c.fg),
                      ),
                    ),
                    if (share != null) PoolSharePill(state: share.state, compact: true),
                  ],
                ),
                Text(
                  widget.project.path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.mono(11.1429, height: 16.5, color: c.mutedFg),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: _loading
              ? Center(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 10 * k,
                    children: [
                      Spinner(size: 16 * k, color: c.mutedFg),
                      Text('正在读取远程内核与授权状态…', style: settingsNoteStyle(c)),
                    ],
                  ),
                )
              : _loadError != null
              ? Padding(
                  padding: EdgeInsets.all(18 * k),
                  child: PoolNoticeBanner(
                    tone: MetricTone.destructive,
                    icon: TapIcon.circleAlert,
                    title: '无法读取授权信息',
                    body: _loadError!,
                    trailing: TapButton(label: '重试', small: true, onPressed: _load),
                  ),
                )
              : SingleChildScrollView(
                  padding: EdgeInsets.all(18 * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 14 * k,
                    children: [
                      Text(
                        '已授权的远程内核通过本机主动建立的反向同步通道获取副本并执行任务，推送经安全检查后写回本机目录，无需在远程机器手动配置本机网址。',
                        style: settingsNoteStyle(c),
                      ),
                      if (_banner != null)
                        PoolNoticeBanner(
                          tone: _bannerTone,
                          icon: _bannerTone == MetricTone.success ? TapIcon.check : TapIcon.info,
                          body: _banner!,
                          live: true,
                        ),
                      if (_actionError != null && oneStep == null) FormError(_actionError!),
                      if (share != null && share.isBlocked && share.blockedTx != null)
                        PoolNoticeBanner(
                          tone: MetricTone.warning,
                          icon: TapIcon.triangleAlert,
                          title: '存在写回冲突，本机改动已受保护',
                          body: '该项目的同步已暂停，请先在本机处理冲突后恢复远程拉取与写回。',
                          trailing: TapButton(label: '在本机处理冲突', primary: true, small: true, onPressed: _openConflict),
                        ),
                      if (share == null) _buildFirstSharePreviewCard(context),
                      _buildTargetsSection(context, targets, previewReady: previewReady, oneStep: oneStep),
                    ],
                  ),
                ),
        ),
        Container(
          padding: EdgeInsets.fromLTRB(18 * k, 12 * k, 18 * k, 12 * k + bottomInset),
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border(
              top: BorderSide(color: c.border, width: k),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8 * k,
            children: [
              if (_actionError != null && oneStep != null) FormError(_actionError!),
              Row(
                spacing: 8 * k,
                children: [
                  Expanded(
                    // 自成一個讀屏節點：讀得到按鈕為什麼還不能按。
                    child: waiting == null
                        ? const SizedBox.shrink()
                        : Semantics(container: true, child: Text(waiting, style: settingsNoteStyle(c))),
                  ),
                  Semantics(
                    container: true,
                    child: TapButton(
                      label: oneStep != null
                          ? '取消'
                          : focusAuthorized
                          ? '完成并继续'
                          : '完成',
                      primary: focusAuthorized,
                      onPressed: _busyTarget != null ? null : () => Navigator.of(context).pop(_share),
                    ),
                  ),
                  if (oneStep != null)
                    Semantics(
                      container: true,
                      child: TapButton(
                        label: _busyTarget == oneStep.key ? '正在授权…' : '授权并继续',
                        primary: true,
                        busy: _busyTarget == oneStep.key,
                        onPressed: _busyTarget != null || !previewReady
                            ? null
                            : () => unawaited(_grant(oneStep, thenClose: true)),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildFirstSharePreviewCard(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final preview = _preview;
    final ex = _excludes;
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              TapIconView(TapIcon.folderTree, size: 15 * k, color: c.fg2),
              Expanded(
                child: Text(
                  '首次同步范围与安全检查',
                  style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
                ),
              ),
              if (_previewing)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6 * k,
                  children: [
                    Spinner(size: 13 * k, color: c.brand),
                    Text('正在扫描…', style: settingsNoteStyle(c)),
                  ],
                )
              else if (preview != null)
                Text(
                  '${preview.files} 个文件 · ${formatPoolBytes(preview.bytes)}',
                  style: TapText.mono(11.6071, height: 17.0, color: c.fg2),
                ),
            ],
          ),
          if (_previewError != null)
            PoolNoticeBanner(
              tone: MetricTone.destructive,
              icon: TapIcon.circleAlert,
              body: '无法扫描项目目录：$_previewError',
              trailing: TapButton(label: '重新扫描', small: true, onPressed: _runPreview),
            ),
          SettingsCard(
            children: [
              SettingSwitch(
                title: '遵循 .gitignore',
                note: '自动排除各层 .gitignore 与 .git/info/exclude 命中的路径；原有 .git 历史始终隔离。',
                value: _useGitignore,
                onChanged: _previewing || _busyTarget != null
                    ? null
                    : (next) {
                        setState(() => _useGitignore = next);
                        unawaited(_runPreview());
                      },
              ),
            ],
          ),
          Disclosure(
            summary: '自定义与预设排除规则（已选 ${ex.rules.length} 条）',
            open: _excludesOpen,
            onToggle: () => setState(() => _excludesOpen = !_excludesOpen),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10 * k,
              children: [
                PoolExcludeEditor(
                  useGitignore: _useGitignore,
                  onToggleGitignore: (next) {
                    setState(() => _useGitignore = next);
                    unawaited(_runPreview());
                  },
                  selectedPresets: _selectedPresets,
                  onTogglePreset: (preset) {
                    setState(() {
                      if (_selectedPresets.contains(preset)) {
                        _selectedPresets.remove(preset);
                      } else {
                        _selectedPresets.add(preset);
                      }
                    });
                    unawaited(_runPreview());
                  },
                  customController: _customExcludes,
                  error: ex.error,
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TapButton(
                    label: '应用规则并重新扫描',
                    small: true,
                    onPressed: _previewing || ex.error != null ? null : _runPreview,
                  ),
                ),
              ],
            ),
          ),
          if (_previewStale)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.info,
              body: '排除规则已更改，上方的文件数与安全检查结果已失效。重新扫描后才能授权。',
              trailing: TapButton(label: '重新扫描', small: true, onPressed: ex.error != null ? null : _runPreview),
            ),
          if (preview != null && preview.sensitive.isNotEmpty && !_previewStale) ...[
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.triangleAlert,
              title: '检测到 ${preview.sensitive.length} 个疑似包含凭据或密钥的文件',
              body:
                  preview.sensitive.take(4).join(' · ') +
                  (preview.sensitive.length > 4 ? ' 等 ${preview.sensitive.length} 项' : ''),
              trailing: TapButton(label: '加入排除并重新扫描', small: true, onPressed: _excludeSensitiveAndRescan),
            ),
            CheckRow(
              value: _sensitiveAck,
              onChanged: (v) => setState(() => _sensitiveAck = v),
              title: '已确认上述疑似敏感文件可纳入远程同步',
            ),
          ],
        ],
      ),
    );
  }

  List<_AuthorizeTarget> _buildUnauthorizedLegacyInbound(List<_AuthorizeTarget> primaryTargets) {
    final coveredIds = <String>{
      for (final t in primaryTargets)
        if (t.backendId != null && t.backendId!.isNotEmpty) t.backendId!,
    };
    final share = _share;
    return [
      for (final peer in _peers)
        if (peer.serverId == null &&
            peer.backendId.isNotEmpty &&
            !coveredIds.contains(peer.backendId) &&
            !(share != null && share.peers.contains(peer.backendId)))
          _AuthorizeTarget(
            key: 'legacy-peer:${peer.backendId}',
            grantTarget: peer.backendId,
            name: peer.name.isNotEmpty ? peer.name : peer.backendId,
            backendId: peer.backendId,
            peer: peer,
            online: peer.connected && peer.deviceValid,
            idleSleeping: false,
            supportsReverse: false,
            legacyPeerReady: peer.deviceValid,
            authorized: false,
            isLegacyInbound: true,
          ),
    ];
  }

  Widget _buildTargetsSection(
    BuildContext context,
    List<_AuthorizeTarget> targets, {
    required bool previewReady,
    _AuthorizeTarget? oneStep,
  }) {
    final k = cssPx(context);
    final existingUrls = {
      for (final s in _servers)
        if (s.url.trim().isNotEmpty) s.url,
    };
    final existingBackendIds = {
      for (final s in _servers)
        if (s.backendId != null && s.backendId!.isNotEmpty) s.backendId!,
    };
    final legacyInbound = _buildUnauthorizedLegacyInbound(targets);
    Widget? legacySection;
    if (legacyInbound.isNotEmpty) {
      legacySection = Disclosure(
        summary: '旧版被动连入的内核（${legacyInbound.length}，由对方连接本机）',
        open: _legacyInboundOpen,
        onToggle: () => setState(() => _legacyInboundOpen = !_legacyInboundOpen),
        child: Padding(
          padding: EdgeInsets.only(top: 6 * k),
          child: SettingsCard(
            children: [
              for (final target in legacyInbound)
                _TargetRow(
                  target: target,
                  focused: false,
                  busy: _busyTarget == target.key,
                  anyBusy: _busyTarget != null,
                  previewReady: previewReady,
                  confirmingRevoke: _confirmRevokeKey == target.key,
                  onGrant: () => unawaited(_grant(target)),
                  onAskRevoke: () => setState(() => _confirmRevokeKey = target.key),
                  onCancelRevoke: () => setState(() => _confirmRevokeKey = null),
                  onConfirmRevoke: () => unawaited(_revoke(target)),
                ),
            ],
          ),
        ),
      );
    }

    if (targets.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12 * k,
        children: [
          SettingsSection(
            title: '连接远程执行内核',
            children: [
              Padding(
                padding: EdgeInsets.all(14 * k),
                child: PoolOutboundConnect(
                  key: const ValueKey('authorize-outbound-connect'),
                  title: '尚未连接远程执行内核',
                  onConnected: (_) async => _load(silent: true),
                  nextStep: '点击上方「授权」即可启用远程执行。',
                  boxed: false,
                  workspace: widget.workspace,
                  api: _local?.api,
                  existingUrls: existingUrls,
                  existingBackendIds: existingBackendIds,
                  showSavedDirectServers: false,
                  directApiBuilder: widget.directApiBuilder,
                ),
              ),
            ],
          ),
          ?legacySection,
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12 * k,
      children: [
        SettingsSection(
          title: '本机外连的远程内核（${targets.length}）',
          children: [
            for (final target in targets)
              _TargetRow(
                target: target,
                focused: widget.focusServerId != null && target.serverId == widget.focusServerId,
                grantable: !identical(target, oneStep),
                busy: _busyTarget == target.key,
                anyBusy: _busyTarget != null,
                previewReady: previewReady,
                confirmingRevoke: _confirmRevokeKey == target.key,
                onGrant: () => unawaited(_grant(target)),
                onAskRevoke: () => setState(() => _confirmRevokeKey = target.key),
                onCancelRevoke: () => setState(() => _confirmRevokeKey = null),
                onConfirmRevoke: () => unawaited(_revoke(target)),
              ),
            if (_addingServer)
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 10 * k,
                  children: [
                    PoolOutboundConnect(
                      key: const ValueKey('authorize-outbound-connect-more'),
                      title: '连接新的远程执行内核',
                      onConnected: (_) async => _load(silent: true),
                      nextStep: '点击上方「授权」即可启用远程执行。',
                      boxed: false,
                      workspace: widget.workspace,
                      api: _local?.api,
                      existingUrls: existingUrls,
                      existingBackendIds: existingBackendIds,
                      showSavedDirectServers: false,
                      directApiBuilder: widget.directApiBuilder,
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TapButton(
                        label: '收起',
                        small: true,
                        onPressed: () => setState(() => _addingServer = false),
                      ),
                    ),
                  ],
                ),
              )
            else
              SettingsEntry(
                icon: TapIcon.plus,
                title: '连接新的远程执行内核',
                meta: const ['本机主动连接'],
                onTap: () => setState(() => _addingServer = true),
              ),
          ],
        ),
        ?legacySection,
      ],
    );
  }
}

class _TargetRow extends StatelessWidget {
  const _TargetRow({
    required this.target,
    required this.focused,
    required this.busy,
    required this.anyBusy,
    required this.previewReady,
    this.grantable = true,
    required this.confirmingRevoke,
    required this.onGrant,
    required this.onAskRevoke,
    required this.onCancelRevoke,
    required this.onConfirmRevoke,
  });

  final _AuthorizeTarget target;
  final bool focused;
  final bool busy;
  final bool anyBusy;
  final bool previewReady;

  /// false 時不放「授权」按鈕（底部的「授权并继续」就是授權這一台）。
  final bool grantable;
  final bool confirmingRevoke;
  final VoidCallback onGrant;
  final VoidCallback onAskRevoke;
  final VoidCallback onCancelRevoke;
  final VoidCallback onConfirmRevoke;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final statusLabel = target.isSavedDirectOnly
        ? '此设备直连'
        : target.isLegacyInbound
        ? '旧版被动连入'
        : target.online
        ? '已连接'
        : target.idleSleeping
        ? '闲置待唤醒'
        : (target.remote?.state == 'unauthorized' ? '登录已失效' : '连接已断开');
    final statusTone = target.isSavedDirectOnly
        ? MetricTone.brand
        : target.isLegacyInbound
        ? MetricTone.neutral
        : target.online
        ? MetricTone.success
        : (target.remote?.state == 'unauthorized' ? MetricTone.warning : MetricTone.neutral);

    return Container(
      color: focused ? mix(c.brand, theme.dark ? 0.10 : 0.06, c.panelBg, space: MixSpace.oklab) : null,
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Row(
            spacing: 10 * k,
            children: [
              TapIconView(
                target.remote != null ? serverIcon(target.remote!) : TapIcon.server,
                size: 16 * k,
                color: target.canGrant || target.authorized ? c.fg2 : c.mutedFg,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 3 * k,
                  children: [
                    Wrap(
                      spacing: 6 * k,
                      runSpacing: 4 * k,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          target.name,
                          style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                        ),
                        MetricPill(text: statusLabel, tone: statusTone, dot: target.online, compact: true),
                        if (target.authorized)
                          const MetricPill(text: '已授权', tone: MetricTone.success, dot: true, compact: true),
                      ],
                    ),
                    if (target.isSavedDirectOnly)
                      Text(
                        '已在当前设备保存（${target.directServer!.displayAddress}），点击后由本机内核主动建立反向同步通道并授权',
                        style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                      )
                    else if (target.isLegacyInbound)
                      Text('由对方内核主动连接本机（旧版方式）', style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg))
                    else if (!target.canGrant && !target.authorized)
                      Text('需升级远程内核以支持反向同步通道', style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg))
                    else if (target.supportsReverse)
                      Text(
                        target.authorized ? '已启用反向同步通道，可直接在此远程内核执行项目任务' : '本机主动连接 · 支持反向同步通道，授权后可直接执行并写回本机',
                        style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                      ),
                  ],
                ),
              ),
              if (target.authorized && !confirmingRevoke)
                Semantics(
                  container: true,
                  button: true,
                  enabled: !anyBusy,
                  label: '撤销 ${target.name} 的远程执行授权',
                  excludeSemantics: true,
                  onTap: anyBusy ? null : onAskRevoke,
                  child: TapButton(label: '撤销…', small: true, onPressed: anyBusy ? null : onAskRevoke),
                )
              else if (!target.authorized && grantable)
                Semantics(
                  container: true,
                  button: true,
                  enabled: !anyBusy && previewReady && target.canGrant,
                  label: '授权 ${target.name} 远程执行此项目',
                  excludeSemantics: true,
                  onTap: anyBusy || !previewReady || !target.canGrant ? null : onGrant,
                  child: TapButton(
                    label: busy ? '正在授权…' : (target.isSavedDirectOnly ? '连接并授权' : '授权'),
                    primary: true,
                    small: true,
                    busy: busy,
                    onPressed: anyBusy || !previewReady || !target.canGrant ? null : onGrant,
                  ),
                ),
            ],
          ),
          if (confirmingRevoke)
            Container(
              padding: EdgeInsets.all(10 * k),
              decoration: BoxDecoration(
                color: mix(c.destructive, 0.05, c.bg),
                border: Border.all(color: mix(c.destructive, 0.35, c.border), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  Text(
                    '撤销「${target.name}」的远程执行授权？撤销后该远程内核无法继续拉取或推送此项目；远程机器上已复制的副本文件保留。',
                    style: TapText.sans(11.6071, height: 17.5, color: c.fg),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 8 * k,
                    children: [
                      TapButton(label: '取消', small: true, onPressed: anyBusy ? null : onCancelRevoke),
                      ArmedDangerButton(label: busy ? '正在撤销…' : '确认撤销', onPressed: anyBusy ? null : onConfirmRevoke),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
