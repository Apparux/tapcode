// 共享文件夹總覽頁（设置 → 执行内核 → 共享文件夹）。
// 上段「本机共享出去」展示本機共享目錄（衝突封鎖置頂、狀態標籤、路徑與授權摘要），支援開啟共享向導、進入詳情或直達衝突處理；
// 下段「来自其他执行内核」展示已添加副本與來源伺服器可用共享（按來源執行內核分組），支援添加、取得本地副本、移除條目與進入副本詳情；
// 經中轉查看時降級為唯讀；監聽事件連線 `{type:"pool",...}` 即時重新整理。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/pool.dart';
import '../../logic/pool_guide.dart';
import '../../logic/worktree.dart' show sessionWorkPath;
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import '../../ui/ui_scale.dart';
import 'parts.dart';
import 'pool_detail.dart';
import 'pool_guide_diagrams.dart';
import 'pool_guide_page.dart';
import 'pool_parts.dart';
import 'pool_replica_detail.dart';
import 'pool_wizard.dart';
import 'settings.dart';

/// 設定的「共享文件夹」主頁。
class PoolPage extends StatefulWidget {
  const PoolPage({super.key});

  @override
  State<PoolPage> createState() => _PoolPageState();
}

class _PoolPageState extends State<PoolPage> {
  // A 端狀態
  var _loading = true;
  String? _error;
  var _shares = <PoolShare>[];
  var _peers = <PoolPeer>[];
  var _writable = false;

  // B 端狀態
  var _replicasLoading = true;
  String? _replicasError;
  var _replicas = <PoolReplica>[];
  var _servers = <PoolSourceServer>[];
  var _replicasWritable = false;
  var _availableByServer = <String, List<PoolAvailableShare>>{};
  var _availableErrorByServer = <String, ({String? code, String message})>{};

  // 來自其他執行內核區塊的行內操作狀態
  final _addingKeys = <String>{};
  final _cloningIds = <String>{};
  String? _confirmRemoveId;
  var _removing = false;
  String? _bActionError;
  String? _bNotice;
  PoolReplica? _archiveReplica;
  PoolArchivePrompt? _archivePrompt;
  var _archivePromptUpdated = false;
  String? _archiveError;

  ServerSpace? _boundSpace;
  SettingsController? _controller;
  Api? _boundApi;
  var _aGen = 0;
  var _bGen = 0;

  void _onPoolMessage(Map<String, dynamic> message) {
    final event = PoolEvent.fromMessage(message);
    if (event == null) return;
    if (event.affectsShares) unawaited(_loadShares(silent: true));
    if (event.affectsReplicas) unawaited(_loadReplicas(silent: true));
  }

  Map<String, PoolPeer> get _peersById => {for (final peer in _peers) peer.backendId: peer};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = SettingsScope.of(context);
    final api = controller.scopedApi;
    if (_boundApi != api) {
      _controller = controller;
      _boundApi = api;
      _boundSpace?.unlisten(_onPoolMessage);
      _boundSpace = controller.spaceFor(controller.viewed);
      _boundSpace?.listen(_onPoolMessage);
      unawaited(_loadAll());
    }
  }

  @override
  void dispose() {
    _boundSpace?.unlisten(_onPoolMessage);
    for (final transfer in _transfers.values) {
      transfer.dispose();
    }
    super.dispose();
  }

  /// 正在取得的副本的進度；這一頁自己開始的，與打開時已經在進行的（[_followClones]）。
  final _transfers = <String, PoolTransfer>{};

  /// 跟不上進度的（舊版後端）：不再每次重讀清單都問一遍。
  final _unfollowable = <String>{};

  void _endTransfer(String id) => _transfers.remove(id)?.dispose();

  /// 別的裝置、別的頁面開始的取得：跟著看進度，結束時重讀清單。
  void _followClones(List<PoolReplica> replicas) {
    for (final replica in replicas) {
      if (!replica.isCloning || _transfers.containsKey(replica.id) || _unfollowable.contains(replica.id)) continue;
      final transfer = _transfers[replica.id] = PoolTransfer();
      unawaited(
        _poolApi
            .followClone(replica.id, transfer)
            .then(
              (_) {},
              onError: (Object error) {
                if (!isPoolCancelled(error)) _unfollowable.add(replica.id);
              },
            )
            .whenComplete(() {
              if (!mounted || !identical(_transfers[replica.id], transfer)) return;
              setState(() => _endTransfer(replica.id));
              unawaited(_loadReplicas(silent: true));
            }),
      );
    }
  }

  PoolApi get _poolApi => PoolApi(_boundApi ?? SettingsScope.of(context).scopedApi);

  Future<void> _loadAll({bool silent = false}) =>
      Future.wait([_loadShares(silent: silent), _loadReplicas(silent: silent)]);

  Future<void> _loadShares({bool silent = false}) async {
    final controller = _controller;
    if (controller != null && !controller.kernelPool) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = null;
          _shares = const [];
          _writable = false;
        });
      }
      return;
    }
    final gen = ++_aGen;
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final list = await _poolApi.listShares();
      final peers = await _poolApi.listPeers().catchError((_) => _peers);
      if (!mounted || gen != _aGen) return;
      final sorted = sortPoolShares(list.shares);
      setState(() {
        _shares = sorted;
        _peers = peers;
        _writable = list.writable && !(controller?.viewingRelay ?? false);
        _loading = false;
        _error = null;
      });
      controller?.setPoolHasConflict(list.hasBlocked);
    } catch (error) {
      if (!mounted || gen != _aGen) return;
      if (!silent) {
        setState(() {
          _loading = false;
          _error = error is ApiError ? error.message : error.toString();
        });
      }
    }
  }

  Future<void> _loadReplicas({bool silent = false}) async {
    final controller = _controller;
    if (controller != null && !controller.kernelPool) {
      if (mounted) {
        setState(() {
          _replicasLoading = false;
          _replicasError = null;
          _replicas = const [];
          _servers = const [];
          _replicasWritable = false;
          _availableByServer = {};
          _availableErrorByServer = {};
        });
      }
      return;
    }
    final gen = ++_bGen;
    if (!silent) {
      setState(() {
        _replicasLoading = true;
        _replicasError = null;
      });
    }
    try {
      final list = await _poolApi.listReplicas();
      if (!mounted || gen != _bGen) return;
      setState(() {
        _replicas = list.replicas;
        _servers = list.servers;
        _replicasWritable = list.writable && !(controller?.viewingRelay ?? false);
        _replicasLoading = false;
        _replicasError = null;
        _followClones(list.replicas);
      });
      final pendingId = controller?.takePendingPoolReplicaId();
      if (pendingId != null && pendingId.isNotEmpty) {
        PoolReplica? target;
        for (final item in list.replicas) {
          if (item.id == pendingId) {
            target = item;
            break;
          }
        }
        if (target != null) {
          final server = list.servers.where((s) => s.id == target!.serverId).firstOrNull;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _openReplicaDetail(context, target!, server);
          });
        }
      }
      await _loadAvailableForServers(list.servers, gen);
    } catch (error) {
      if (!mounted || gen != _bGen) return;
      if (!silent) {
        setState(() {
          _replicasLoading = false;
          _replicasError = error is ApiError ? error.message : error.toString();
        });
      }
    }
  }

  /// 已連接的來源伺服器都問：只用訪問凭据添加（未配對）的，後端會在這時換成獨立裝置；換不成時回
  /// `device_required` 並寫明原因，照錯誤顯示在那台伺服器的段落，不讓它在這一頁消失。
  Future<void> _loadAvailableForServers(List<PoolSourceServer> servers, int gen) async {
    final targets = [
      for (final server in servers)
        if (server.connected) server,
    ];
    final nextAvailable = <String, List<PoolAvailableShare>>{};
    final nextErrors = <String, ({String? code, String message})>{};
    await Future.wait([
      for (final server in targets)
        _poolApi
            .listAvailableFromServer(server.id)
            .then(
              (shares) {
                nextAvailable[server.id] = shares;
              },
              onError: (Object err) {
                if (err is ApiError) {
                  nextErrors[server.id] = (code: err.code, message: err.message);
                } else {
                  nextErrors[server.id] = (code: null, message: '$err');
                }
              },
            ),
    ]);
    if (!mounted || gen != _bGen) return;
    setState(() {
      _availableByServer = nextAvailable;
      _availableErrorByServer = nextErrors;
    });
  }

  Future<void> _retryServerAvailable(PoolSourceServer server) async {
    final gen = _bGen;
    setState(() => _availableErrorByServer.remove(server.id));
    try {
      final shares = await _poolApi.listAvailableFromServer(server.id);
      if (!mounted || gen != _bGen) return;
      setState(() {
        _availableByServer = {..._availableByServer, server.id: shares};
      });
    } catch (err) {
      if (!mounted || gen != _bGen) return;
      final info = err is ApiError ? (code: err.code, message: err.message) : (code: null, message: '$err');
      setState(() {
        _availableErrorByServer = {..._availableErrorByServer, server.id: info};
      });
    }
  }

  Future<void> _addReplica(PoolSourceServer server, PoolAvailableShare share) async {
    final key = '${server.id}:${share.id}';
    if (_addingKeys.contains(key) || !_replicasWritable) return;
    setState(() {
      _addingKeys.add(key);
      _bActionError = null;
    });
    try {
      await _poolApi.addReplica(serverId: server.id, folderId: share.id);
      if (!mounted) return;
      setState(() => _addingKeys.remove(key));
      unawaited(_loadReplicas(silent: true));
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _addingKeys.remove(key);
        _bActionError = err is ApiError ? err.message : '$err';
      });
    }
  }

  Future<void> _cloneReplica(PoolReplica replica, {PoolArchiveConfirm? archiveConfirm}) async {
    if (_cloningIds.contains(replica.id) || !_replicasWritable) return;
    final transfer = PoolTransfer();
    setState(() {
      _endTransfer(replica.id);
      _transfers[replica.id] = transfer;
      _unfollowable.remove(replica.id);
      _cloningIds.add(replica.id);
      _bActionError = null;
      _bNotice = null;
      _archiveError = null;
    });
    try {
      final result = await _poolApi.cloneReplica(replica.id, archiveConfirm: archiveConfirm, transfer: transfer);
      if (!mounted) return;
      setState(() {
        _cloningIds.remove(replica.id);
        _endTransfer(replica.id);
        if (_archiveReplica?.id == replica.id) {
          _archiveReplica = null;
          _archivePrompt = null;
          _archivePromptUpdated = false;
          _archiveError = null;
        }
        if (result.archived != null) _bNotice = result.archived!.noticeText();
      });
      unawaited(_loadReplicas(silent: true));
    } catch (err) {
      if (!mounted) return;
      final prompt = PoolArchivePrompt.fromApiError(err);
      setState(() {
        _cloningIds.remove(replica.id);
        _endTransfer(replica.id);
        if (prompt != null) {
          _archiveReplica = replica;
          _archivePrompt = prompt;
          _archivePromptUpdated = archiveConfirm != null;
          _archiveError = null;
          _bActionError = null;
        } else if (_archiveReplica?.id == replica.id && err is ApiError && err.code == 'directory_in_use') {
          _archiveError = err.message;
          _bActionError = null;
        } else if (_archiveReplica?.id == replica.id && archiveConfirm != null) {
          _archiveError = err is ApiError ? err.message : '$err';
          _bActionError = null;
        } else if (!isPoolCancelled(err)) {
          _bActionError = err is ApiError ? err.message : '$err';
        }
      });
      unawaited(_loadReplicas(silent: true));
    }
  }

  Future<void> _removeReplica(PoolReplica replica) async {
    if (_removing || !_replicasWritable) return;
    setState(() {
      _removing = true;
      _bActionError = null;
    });
    try {
      await _poolApi.removeReplica(replica.id);
      if (!mounted) return;
      setState(() {
        _removing = false;
        _confirmRemoveId = null;
      });
      unawaited(_loadReplicas(silent: true));
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _removing = false;
        _bActionError = err is ApiError ? err.message : '$err';
      });
    }
  }

  Future<void> _openCreateWizard(BuildContext context) async {
    final created = await showPoolCreateWizard(
      context,
      api: _boundApi ?? SettingsScope.of(context).scopedApi,
      existingSharePaths: [for (final share in _shares) share.path],
      initialPeers: _peers,
    );
    if (!mounted || created == null) return;
    unawaited(_loadShares(silent: true));
    if (!context.mounted) return;
    _openDetail(context, created, banner: '已开启共享，已生成初始快照');
  }

  void _openDetail(BuildContext context, PoolShare share, {String? banner}) {
    unawaited(
      openLevel(
        context,
        title: share.name,
        back: '共享文件夹',
        builder: (_) => PoolShareDetailPage(
          shareId: share.id,
          initialShare: share,
          initialPeers: _peers,
          initialBanner: banner,
          onChanged: () => unawaited(_loadShares(silent: true)),
        ),
      ),
    );
  }

  void _openConflict(BuildContext context, PoolShare share) {
    final txId = share.blockedTx;
    if (txId == null || txId.isEmpty) {
      _openDetail(context, share);
      return;
    }
    unawaited(
      openLevel(
        context,
        title: '处理写回冲突',
        back: '共享文件夹',
        builder: (_) => PoolConflictPage(
          shareId: share.id,
          shareName: share.name,
          txId: txId,
          peersById: _peersById,
          onResolved: (_) => unawaited(_loadShares(silent: true)),
        ),
      ),
    );
  }

  void _openReplicaDetail(BuildContext context, PoolReplica replica, PoolSourceServer? server) {
    unawaited(
      openLevel(
        context,
        title: replica.name,
        back: '共享文件夹',
        builder: (_) => PoolReplicaDetailPage(
          replicaId: replica.id,
          initialReplica: replica,
          initialServer: server,
          initialWritable: _replicasWritable,
          onChanged: () => unawaited(_loadReplicas(silent: true)),
        ),
      ),
    );
  }

  void _startReplicaSession(BuildContext context, PoolReplica replica) {
    final open = _controller?.onNewReplicaSession;
    if (open == null) return;
    final close = SettingsLevel.of(context)?.onClose;
    if (close != null) {
      close();
    } else {
      Navigator.of(context).maybePop();
    }
    open(replica);
  }

  /// 同一台來源可能登記兩次（自己添加的伺服器，與它主動連回來的通道）：照執行內核的識別合成一組，同一份共享只列一次。
  List<_RemoteServerGroup> _buildRemoteGroups() {
    final serversById = {for (final s in _servers) s.id: s};
    final machines = <String, List<PoolSourceServer>>{};
    for (final s in _servers) {
      (machines[s.machine] ??= []).add(s);
    }
    String machineOf(PoolReplica r) => serversById[r.serverId]?.machine ?? r.serverId;
    for (final r in _replicas) {
      machines[machineOf(r)] ??= [];
    }

    String stateOf(PoolReplica r) => effectiveReplicaState(
      r,
      server: serversById[r.serverId],
      available: _availableByServer[r.serverId],
      availableErrorCode: _availableErrorByServer[r.serverId]?.code,
    );

    final groups = <_RemoteServerGroup>[];
    for (final MapEntry(key: machine, value: servers) in machines.entries) {
      final replicas = sortPoolReplicas([
        for (final r in _replicas)
          if (machineOf(r) == machine) r,
      ], stateOf: stateOf);
      // 已有副本的不再列「添加」；只有那份副本的來源登記已經不在（添加時會另取一份）才列。
      final covered = {
        for (final r in replicas)
          if (serversById[r.serverId] case final server? when !server.isReverse || server.connected) r.folderId,
      };
      final unadded = <({PoolSourceServer server, PoolAvailableShare share})>[];
      for (final server in servers) {
        for (final share in _availableByServer[server.id] ?? const <PoolAvailableShare>[]) {
          if (covered.add(share.id)) unadded.add((server: server, share: share));
        }
      }
      final failed = [
        for (final server in servers)
          if (_availableErrorByServer[server.id] case final error? when error.code != 'disabled')
            (server: server, error: error),
      ];
      final answered = servers.any((server) => _availableByServer.containsKey(server.id));
      if (replicas.isEmpty && unadded.isEmpty && (answered || failed.isEmpty)) continue;

      final named = servers.where((s) => !s.isReverse).followedBy(servers).where((s) => s.name.isNotEmpty).firstOrNull;
      groups.add(
        _RemoteServerGroup(
          serverName:
              named?.name ?? replicas.map((r) => r.serverName).where((name) => name.isNotEmpty).firstOrNull ?? machine,
          online: servers.any((server) {
            final code = _availableErrorByServer[server.id]?.code;
            return server.connected && code != 'server_unreachable' && code != 'server_disconnected';
          }),
          replicas: [
            for (final r in replicas) (replica: r, effectiveState: stateOf(r), server: serversById[r.serverId]),
          ],
          unadded: unadded,
          failed: answered ? const [] : failed,
        ),
      );
    }
    return groups;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final controller = SettingsScope.of(context);

    if (!controller.kernelPool) {
      return const SettingsEmpty('当前执行内核暂不支持共享文件夹。', inCard: false);
    }

    // 兩段都讀到才排版：哪一段在前面看本機有沒有共享、有沒有別台的副本。
    if ((_loading && _shares.isEmpty) || (_replicasLoading && _replicas.isEmpty)) {
      return Padding(
        padding: EdgeInsets.symmetric(vertical: 40 * k),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          spacing: 10 * k,
          children: [
            Spinner(size: 16 * k, color: c.mutedFg),
            Text('正在读取共享文件夹…', style: settingsNoteStyle(c)),
          ],
        ),
      );
    }

    final peersById = _peersById;
    final readOnly = controller.viewingRelay || (!_loading && !_writable) || (!_replicasLoading && !_replicasWritable);
    final remoteGroups = _buildRemoteGroups();
    final remoteTotal = remoteGroups.fold<int>(0, (acc, g) => acc + g.replicas.length + g.unadded.length);
    final showQuickSteps =
        !_loading &&
        !_replicasLoading &&
        _error == null &&
        _replicasError == null &&
        _shares.isEmpty &&
        _replicas.isEmpty;

    // 本机共享出去
    final localSection = <Widget>[
      if (_error != null && _shares.isEmpty)
        PoolNoticeBanner(
          tone: MetricTone.destructive,
          icon: TapIcon.circleAlert,
          title: '无法读取共享文件夹列表',
          body: _error!,
          trailing: TapButton(label: '重试', small: true, onPressed: _loadShares),
        )
      else if (_shares.isEmpty)
        SettingsSection(
          title: '本机共享出去',
          children: [
            Padding(
              padding: EdgeInsets.all(16 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 10 * k,
                children: [
                  Text(
                    '尚未共享任何文件夹',
                    style: TapText.sans(13.0, height: 19.5, weight: FontWeight.w500, color: c.fg),
                  ),
                  Text('选择本机目录并确认排除规则与文件预览后，即可授权本机已连接的远程执行内核访问（或直接连接新的远程执行内核）。', style: settingsNoteStyle(c)),
                  if (_writable)
                    TapButton(label: '共享本地文件夹', primary: true, onPressed: () => unawaited(_openCreateWizard(context))),
                ],
              ),
            ),
          ],
        )
      else
        SettingsSection(
          title: '本机共享出去（${_shares.length}）',
          children: [
            for (final share in _shares)
              _ShareOverviewRow(
                share: share,
                peersById: peersById,
                writable: _writable,
                onOpenDetail: () => _openDetail(context, share),
                onOpenConflict: () => _openConflict(context, share),
              ),
            if (_writable)
              SettingsEntry(icon: TapIcon.plus, title: '共享本地文件夹', onTap: () => unawaited(_openCreateWizard(context))),
          ],
        ),
    ];

    // 来自其他执行内核
    final remoteSection = <Widget>[
      if (_bNotice != null)
        PoolNoticeBanner(tone: MetricTone.success, icon: TapIcon.circleCheck, body: _bNotice!, live: true),
      if (_archivePrompt != null && _archiveReplica != null && _replicasWritable)
        PoolBranchChoiceCard.archive(
          archivePrompt: _archivePrompt!,
          archiveUpdated: _archivePromptUpdated,
          busy: _cloningIds.contains(_archiveReplica!.id),
          error: _archiveError,
          onArchiveConfirm: () =>
              unawaited(_cloneReplica(_archiveReplica!, archiveConfirm: _archivePrompt!.toConfirm())),
          onCancel: () => setState(() {
            _archiveReplica = null;
            _archivePrompt = null;
            _archivePromptUpdated = false;
            _archiveError = null;
          }),
        ),
      if (_bActionError != null) FormError(_bActionError!),
      if (_replicasError != null && _replicas.isEmpty)
        PoolNoticeBanner(
          tone: MetricTone.destructive,
          icon: TapIcon.circleAlert,
          title: '无法查询远端共享列表',
          body: _replicasError!,
          trailing: TapButton(label: '重试', small: true, onPressed: _loadReplicas),
        )
      else if (remoteGroups.isEmpty)
        SettingsSection(
          title: '来自其他执行内核',
          children: [
            Padding(
              padding: EdgeInsets.all(16 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 6 * k,
                children: [
                  Text(
                    '尚无来自其他执行内核的共享文件夹',
                    style: TapText.sans(13.0, height: 19.5, weight: FontWeight.w500, color: c.fg),
                  ),
                  Text(
                    '可在主导端项目的「远程执行授权」或来源执行内核的「设置 → 执行内核 → 共享文件夹」中授权本机，无需在远程机器手动填写主导端网址。',
                    style: settingsNoteStyle(c),
                  ),
                ],
              ),
            ),
          ],
        )
      else
        SettingsSection(
          title: remoteTotal > 0 ? '来自其他执行内核（$remoteTotal）' : '来自其他执行内核',
          children: [
            for (final group in remoteGroups) ...[
              _RemoteServerHeader(
                name: group.serverName,
                online: group.online,
                error: group.failed.firstOrNull?.error,
                onRetry: () {
                  for (final item in group.failed) {
                    unawaited(_retryServerAvailable(item.server));
                  }
                },
              ),
              for (final item in group.replicas)
                _ReplicaOverviewRow(
                  replica: item.replica,
                  effectiveState: item.effectiveState,
                  serverName: group.serverName,
                  sessionCount: _boundSpace == null
                      ? 0
                      : poolReplicaSessions(
                          item.replica,
                          _boundSpace!.sessions,
                          (s) => sessionWorkPath(
                            s.worktree,
                            _boundSpace!.projects.where((p) => p.id == s.projectId).firstOrNull?.path,
                            s.directory,
                          ),
                        ).length,
                  writable: _replicasWritable,
                  cloning: _cloningIds.contains(item.replica.id) || item.effectiveState == 'cloning',
                  transfer: _transfers[item.replica.id],
                  confirmingRemove: _confirmRemoveId == item.replica.id,
                  removing: _removing && _confirmRemoveId == item.replica.id,
                  onOpenDetail: () => _openReplicaDetail(context, item.replica, item.server),
                  onNewSession: controller.onNewReplicaSession == null || controller.viewingRelay
                      ? null
                      : () => _startReplicaSession(context, item.replica),
                  onClone: () => unawaited(_cloneReplica(item.replica)),
                  onAskRemove: () => setState(() => _confirmRemoveId = item.replica.id),
                  onCancelRemove: () => setState(() => _confirmRemoveId = null),
                  onConfirmRemove: () => unawaited(_removeReplica(item.replica)),
                ),
              for (final (:server, :share) in group.unadded)
                _AvailableShareRow(
                  share: share,
                  serverName: group.serverName,
                  writable: _replicasWritable,
                  adding: _addingKeys.contains('${server.id}:${share.id}'),
                  onAdd: () => unawaited(_addReplica(server, share)),
                ),
            ],
          ],
        ),
    ];

    return SettingsSections(
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 8 * k,
          children: [
            Expanded(child: Text(poolPageIntro, style: settingsNoteStyle(c))),
            TapTextButton(
              label: poolGuideActionLabel,
              icon: TapIcon.info,
              onPressed: () => unawaited(openPoolGuide(context)),
            ),
          ],
        ),
        if (showQuickSteps)
          SettingsSection(
            title: '使用步骤',
            children: [
              for (final step in poolQuickSteps)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 7 * k,
                    children: [
                      Text(
                        '${step.number}. ${step.title}',
                        style: TapText.sans(12.5357, height: 18.0, weight: FontWeight.w600, color: c.fg),
                      ),
                      PoolQuickStepThumb(kind: step.kind, semantics: step.diagramSemantics),
                      Text(step.detail, style: settingsNoteStyle(c)),
                    ],
                  ),
                ),
            ],
          ),
        if (readOnly)
          PoolNoticeBanner(
            tone: MetricTone.brand,
            icon: TapIcon.info,
            body: controller.viewingRelay && controller.viewedName != null
                ? '正在通过中转查看「${controller.viewedName}」的共享文件夹。开启共享、撤销访问、管理副本与处理冲突请直接连接该执行内核。'
                : '仅直接连接该执行内核时可管理共享文件夹，当前为只读查看。',
          ),

        // 本機還沒有共享、但已有別台的副本時，副本排在前面。
        if (_shares.isEmpty && _error == null && _replicas.isNotEmpty) ...[
          ...remoteSection,
          ...localSection,
        ] else ...[
          ...localSection,
          ...remoteSection,
        ],
      ],
    );
  }
}

class _RemoteServerGroup {
  const _RemoteServerGroup({
    required this.serverName,
    required this.online,
    required this.replicas,
    required this.unadded,
    required this.failed,
  });

  final String serverName;
  final bool online;
  final List<({PoolReplica replica, String effectiveState, PoolSourceServer? server})> replicas;
  final List<({PoolSourceServer server, PoolAvailableShare share})> unadded;

  /// 查不到可用共享的登記；同一台有一筆查得到時是空的。
  final List<({PoolSourceServer server, ({String? code, String message}) error})> failed;
}

class _RemoteServerHeader extends StatelessWidget {
  const _RemoteServerHeader({required this.name, required this.online, this.error, this.onRetry});

  final String name;
  final bool online;
  final ({String? code, String message})? error;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      color: c.muted.withValues(alpha: 0.45),
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 8 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              TapIconView(TapIcon.server, size: 14 * k, color: c.mutedFg),
              Expanded(
                child: Text(
                  '来自 $name',
                  style: TapText.sans(12.0714, height: 18.0, weight: FontWeight.w600, color: c.fg2),
                ),
              ),
              MetricPill(
                text: online ? '已连接' : '连接已断开',
                tone: online ? MetricTone.success : MetricTone.neutral,
                dot: online,
                compact: true,
              ),
            ],
          ),
          if (error != null)
            Row(
              spacing: 8 * k,
              children: [
                Expanded(
                  child: Text(
                    '无法查询远端共享列表：${error!.message}',
                    style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                  ),
                ),
                if (onRetry != null) TapButton(label: '重试', small: true, onPressed: onRetry),
              ],
            ),
        ],
      ),
    );
  }
}

class _ReplicaOverviewRow extends StatelessWidget {
  const _ReplicaOverviewRow({
    required this.replica,
    required this.effectiveState,
    required this.serverName,
    this.sessionCount = 0,
    required this.writable,
    required this.cloning,
    this.transfer,
    required this.confirmingRemove,
    required this.removing,
    required this.onOpenDetail,
    this.onNewSession,
    required this.onClone,
    required this.onAskRemove,
    required this.onCancelRemove,
    required this.onConfirmRemove,
  });

  final PoolReplica replica;
  final String effectiveState;
  final String serverName;
  final int sessionCount;
  final bool writable;
  final bool cloning;
  final PoolTransfer? transfer;
  final bool confirmingRemove;
  final bool removing;
  final VoidCallback onOpenDetail;
  final VoidCallback? onNewSession;
  final VoidCallback onClone;
  final VoidCallback onAskRemove;
  final VoidCallback onCancelRemove;
  final VoidCallback onConfirmRemove;

  String _subtitle() {
    final base = _baseSubtitle();
    if (sessionCount > 0) return '$base · $sessionCount 个会话';
    return base;
  }

  String _baseSubtitle() {
    final latestPush = replica.latestPush;
    switch (effectiveState) {
      case 'not_cloned':
        return '尚未在本地取得副本';
      case 'cloning':
        return '正在从「$serverName」取得本地副本…';
      case 'ready':
        if (replica.isSourcePaused) {
          return poolSourcePausedText(serverName, syncState: replica.sourceState);
        }
        if (replica.isUnrelated) {
          return '本地分支与来源没有共同历史，请切换到来源分支 ${replica.effectiveSourceBranch}';
        }
        if (poolSourceBranchSwitched(replica)) {
          return '来源已切换到 ${replica.sourceBranch}，本地副本当前在 ${replica.branch}';
        }
        final parts = <String>[];
        if (latestPush != null) {
          final pushLabel = poolPushStateLabel(
            latestPush.state,
            serverName: serverName,
            resolution: latestPush.resolution,
          );
          final time = formatPoolTime(latestPush.updatedAt > 0 ? latestPush.updatedAt : latestPush.createdAt);
          parts.add('$pushLabel · $time');
        } else if (replica.checkedAt != null && replica.checkedAt! > 0) {
          parts.add('最近检查于 ${formatPoolTime(replica.checkedAt!)}');
        } else {
          parts.add('已取得本地副本');
        }
        return parts.join(' · ');
      case 'blocked':
        return '来源目录已封锁，请先在「$serverName」处理冲突';
      case 'disconnected':
        return replica.isCloned ? '离线期间可在本地副本正常使用' : '来源执行内核离线，暂无法首次获取';
      case 'revoked':
        return replica.isCloned ? '本地副本已保留，不再与来源同步' : '来源已撤销访问，不再与来源同步';
      case 'rebuilt':
        return '共享历史已重建，需要重新取得本地副本';
      default:
        return replica.error != null && replica.error!.isNotEmpty
            ? replica.error!
            : poolReplicaStateLabel(effectiveState, serverName: serverName);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final isBlocked = effectiveState == 'blocked';
    final isRebuilt = effectiveState == 'rebuilt';
    final isRevoked = effectiveState == 'revoked';
    final isNotCloned = effectiveState == 'not_cloned';
    final latestPush = replica.latestPush;
    final shownBranch = (replica.isCloned && replica.branch != null && replica.branch!.isNotEmpty)
        ? replica.branch
        : replica.sourceBranch;
    final sourceSwitched = effectiveState == 'ready' && poolSourceBranchSwitched(replica);
    final branchHint = shownBranch != null && shownBranch.isNotEmpty
        ? '，分支 $shownBranch${replica.isSourceUnversioned ? '（本地）' : ''}'
        : '';

    final semanticsLabel =
        '来自 $serverName 的共享文件夹 ${replica.name}，${poolReplicaStateLabel(effectiveState, serverName: serverName)}$branchHint，点击查看同步状态';

    final canStartSession =
        onNewSession != null &&
        writable &&
        !isRevoked &&
        (effectiveState == 'ready' || effectiveState == 'not_cloned' || replica.isCloned);
    final newSessionBtn = onNewSession != null && writable && !isRevoked
        ? Semantics(
            container: true,
            button: true,
            enabled: canStartSession,
            label: '在来自 $serverName 的共享文件夹 ${replica.name} 中新建会话',
            excludeSemantics: true,
            onTap: canStartSession ? onNewSession : null,
            child: TapButton(
              label: (effectiveState == 'disconnected' || isBlocked) && replica.isCloned ? '继续本地会话' : '新建会话',
              primary: effectiveState == 'ready',
              small: true,
              onPressed: canStartSession ? onNewSession : null,
            ),
          )
        : null;

    final transferLine = !cloning || transfer == null
        ? null
        : PoolTransferLine(transfer: transfer!, fallback: isRebuilt ? '正在重新取得…' : '正在准备…', writable: writable);
    final actions = <Widget>[
      if (transferLine == null && writable && (isNotCloned || cloning))
        Semantics(
          container: true,
          button: true,
          label: '取得来自 $serverName 的共享文件夹 ${replica.name} 的本地副本',
          excludeSemantics: true,
          onTap: cloning ? null : onClone,
          child: TapButton(
            label: cloning ? '正在取得…' : '取得本地副本',
            primary: true,
            small: true,
            onPressed: cloning ? null : onClone,
          ),
        )
      else if (writable && isRebuilt)
        Semantics(
          container: true,
          button: true,
          label: '重新取得来自 $serverName 的共享文件夹 ${replica.name}',
          excludeSemantics: true,
          onTap: cloning ? null : onClone,
          child: TapButton(
            label: cloning ? '正在重新取得…' : '重新取得',
            primary: true,
            small: true,
            onPressed: cloning ? null : onClone,
          ),
        )
      else if (writable && isRevoked)
        Semantics(
          container: true,
          button: true,
          label: '移除 ${replica.name} 的条目（保留本地文件）',
          excludeSemantics: true,
          onTap: removing ? null : onAskRemove,
          child: TapButton(
            label: '移除条目（保留本地文件）',
            quietDanger: true,
            small: true,
            onPressed: removing ? null : onAskRemove,
          ),
        ),
      ?newSessionBtn,
    ];

    final infoRow = FocusTap(
      onTap: onOpenDetail,
      radius: 0,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: semanticsLabel,
        excludeSemantics: true,
        onTap: onOpenDetail,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onOpenDetail,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: 10 * k,
            children: [
              TapIconView(
                isBlocked || isRebuilt ? TapIcon.triangleAlert : TapIcon.folder,
                size: 16 * k,
                color: isBlocked || isRebuilt ? c.warning : c.mutedFg,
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
                          replica.name,
                          style: TapText.sans(13.0, height: 19.0, weight: FontWeight.w500, color: c.fg),
                        ),
                        PoolReplicaPill(state: effectiveState, serverName: serverName),
                        if (shownBranch != null && shownBranch.isNotEmpty)
                          PoolBranchBadge(branch: shownBranch, versioned: replica.sourceVersioned),
                        if (effectiveState == 'ready' && replica.isSourcePaused)
                          const MetricPill(text: '已暂停同步', tone: MetricTone.warning, compact: true)
                        else if (effectiveState == 'ready' && replica.isUnrelated)
                          const MetricPill(text: '无共同历史', tone: MetricTone.warning, compact: true)
                        else if (sourceSwitched)
                          MetricPill(text: '来源已切换到 ${replica.sourceBranch}', tone: MetricTone.brand, compact: true)
                        else ...[
                          if (effectiveState == 'ready' && latestPush != null)
                            PoolPushPill(
                              state: latestPush.state,
                              serverName: serverName,
                              resolution: latestPush.resolution,
                            ),
                          if (effectiveState == 'ready' && replica.hasUpdate)
                            const MetricPill(text: '有新版本', tone: MetricTone.brand, compact: true),
                        ],
                      ],
                    ),
                    if (replica.isCloned)
                      Text(
                        replica.path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(11.6071, height: 17.0, color: c.fg2),
                      ),
                    // 取得中：下面那一行已經寫著進度。
                    if (transferLine == null)
                      Text(
                        _subtitle(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                      ),
                  ],
                ),
              ),
              if (mobile) TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
            ],
          ),
        ),
      ),
    );

    return Container(
      decoration: isBlocked || isRebuilt
          ? BoxDecoration(
              border: Border(
                left: BorderSide(color: c.warning, width: 3 * k),
              ),
            )
          : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: 56 * k),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8 * k,
            children: [
              if (mobile) ...[
                infoRow,
                if (actions.isNotEmpty)
                  Padding(
                    padding: EdgeInsets.only(left: 26 * k),
                    child: Wrap(spacing: 8 * k, runSpacing: 6 * k, children: actions),
                  ),
              ] else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: 10 * k,
                  children: [
                    Expanded(child: infoRow),
                    for (final btn in actions) btn,
                    ExcludeSemantics(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onOpenDetail,
                        child: Padding(
                          padding: EdgeInsets.symmetric(vertical: 8 * k),
                          child: TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
                        ),
                      ),
                    ),
                  ],
                ),
              if (transferLine != null)
                Padding(
                  padding: EdgeInsets.only(left: 26 * k),
                  child: transferLine,
                ),
              if (confirmingRemove)
                Container(
                  padding: EdgeInsets.all(10 * k),
                  decoration: BoxDecoration(
                    color: c.bg,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 8 * k,
                    children: [
                      Text(
                        '仅从列表移除「${replica.name}」的共享条目与推送记录，不会删除本地副本目录中的文件。',
                        style: TapText.sans(11.6071, height: 17.5, color: c.fg),
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        spacing: 8 * k,
                        children: [
                          TapButton(label: '取消', small: true, onPressed: removing ? null : onCancelRemove),
                          ArmedDangerButton(
                            label: removing ? '正在移除…' : '确认移除条目',
                            onPressed: removing ? null : onConfirmRemove,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AvailableShareRow extends StatelessWidget {
  const _AvailableShareRow({
    required this.share,
    required this.serverName,
    required this.writable,
    required this.adding,
    required this.onAdd,
  });

  final PoolAvailableShare share;
  final String serverName;
  final bool writable;
  final bool adding;
  final VoidCallback? onAdd;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final mappedState = switch (share.state) {
      'blocked' => 'blocked',
      'paused' => 'paused',
      'missing' => 'missing',
      _ => 'not_cloned',
    };
    final isBlocked = mappedState == 'blocked';
    final isSourcePaused = share.isSourcePaused;
    final note = isBlocked
        ? '来源目录已封锁，请先在「$serverName」处理冲突'
        : isSourcePaused
        ? poolSourcePausedText(serverName, syncState: share.syncState)
        : '尚未添加到本机，添加后可取得本地副本';

    final addButton = writable
        ? Semantics(
            container: true,
            button: true,
            label: '添加来自 $serverName 的共享文件夹 ${share.name}',
            excludeSemantics: true,
            onTap: adding || isBlocked ? null : onAdd,
            child: TapButton(
              label: adding ? '正在添加…' : '添加',
              primary: !isBlocked,
              small: true,
              onPressed: adding || isBlocked ? null : onAdd,
            ),
          )
        : null;

    final info = Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      spacing: 10 * k,
      children: [
        TapIconView(
          isBlocked ? TapIcon.triangleAlert : TapIcon.folder,
          size: 16 * k,
          color: isBlocked ? c.warning : c.mutedFg,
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
                    share.name,
                    style: TapText.sans(13.0, height: 19.0, weight: FontWeight.w500, color: c.fg),
                  ),
                  PoolReplicaPill(state: mappedState, serverName: serverName),
                  if (isSourcePaused)
                    const MetricPill(text: '已暂停同步', tone: MetricTone.warning, compact: true)
                  else if (share.branch != null && share.branch!.isNotEmpty)
                    PoolBranchBadge(branch: share.branch, versioned: share.versioned),
                ],
              ),
              Text(
                note,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
              ),
            ],
          ),
        ),
      ],
    );

    return Container(
      decoration: isBlocked
          ? BoxDecoration(
              border: Border(
                left: BorderSide(color: c.warning, width: 3 * k),
              ),
            )
          : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: 56 * k),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
          child: mobile
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 8 * k,
                  children: [
                    info,
                    if (addButton != null)
                      Padding(
                        padding: EdgeInsets.only(left: 26 * k),
                        child: addButton,
                      ),
                  ],
                )
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: 10 * k,
                  children: [
                    Expanded(child: info),
                    ?addButton,
                  ],
                ),
        ),
      ),
    );
  }
}

class _ShareOverviewRow extends StatelessWidget {
  const _ShareOverviewRow({
    required this.share,
    required this.peersById,
    required this.writable,
    required this.onOpenDetail,
    required this.onOpenConflict,
  });

  final PoolShare share;
  final Map<String, PoolPeer> peersById;
  final bool writable;
  final VoidCallback onOpenDetail;
  final VoidCallback onOpenConflict;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);

    final peerNames = [for (final id in share.peers.take(2)) poolPeerName(id, peersById)];
    final peerDesc = share.peers.isEmpty
        ? '尚未授权执行内核'
        : '已授权 ${share.peers.length} 台（${peerNames.join('、')}${share.peers.length > 2 ? ' 等' : ''}）';
    final meta = [
      peerDesc,
      if (share.isSourcePaused)
        isPoolSyncPausedNoGit(share.syncState)
            ? '未找到原 Git 仓库，已暂停同步'
            : isPoolSyncPausedDetachedOrRebase(share.syncState)
            ? '当前不在任何分支上，已暂停同步'
            : '已暂停同步'
      else if (share.isMissing)
        '需要重新关联目录'
      else
        '更新于 ${formatPoolTime(share.updatedAt)}',
    ].join(' · ');

    final semanticsLabel = share.isBlocked
        ? '共享文件夹 ${share.name}，写回冲突，已封锁，点击查看详情'
        : '共享文件夹 ${share.name}，${poolShareStateLabel(share.state)}，已授权 ${share.peers.length} 台执行内核，点击查看详情';

    final conflictBtn = share.isBlocked
        ? Semantics(
            container: true,
            button: true,
            label: writable ? '处理 ${share.name} 的写回冲突' : '查看 ${share.name} 的写回冲突',
            excludeSemantics: true,
            onTap: onOpenConflict,
            child: TapButton(
              label: writable ? '处理冲突' : '查看冲突',
              primary: writable,
              small: true,
              onPressed: onOpenConflict,
            ),
          )
        : null;

    // 卡片本體與「处理冲突」各自獨立宣告語意節點，避免外層 button 合併按鈕熱區與無障礙焦點。
    final infoRow = FocusTap(
      onTap: onOpenDetail,
      radius: 0,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: semanticsLabel,
        excludeSemantics: true,
        onTap: onOpenDetail,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onOpenDetail,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: 10 * k,
            children: [
              TapIconView(
                share.isBlocked || share.isMissing ? TapIcon.triangleAlert : TapIcon.folder,
                size: 16 * k,
                color: share.isBlocked || share.isMissing ? c.warning : c.mutedFg,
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
                          share.name,
                          style: TapText.sans(13.0, height: 19.0, weight: FontWeight.w500, color: c.fg),
                        ),
                        PoolSharePill(state: share.state, compact: true),
                        if (share.isSourcePaused)
                          const MetricPill(text: '已暂停同步', tone: MetricTone.warning, compact: true)
                        else if (share.branch != null && share.branch!.isNotEmpty)
                          PoolBranchBadge(branch: share.branch, versioned: share.versioned),
                      ],
                    ),
                    Text(
                      share.path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.mono(11.6071, height: 17.0, color: c.fg2),
                    ),
                    Text(
                      meta,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                    ),
                  ],
                ),
              ),
              if (mobile || conflictBtn == null) TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
            ],
          ),
        ),
      ),
    );

    return Container(
      decoration: share.isBlocked
          ? BoxDecoration(
              border: Border(
                left: BorderSide(color: c.warning, width: 3 * k),
              ),
            )
          : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: 56 * k),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
          child: mobile
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 8 * k,
                  children: [
                    infoRow,
                    if (conflictBtn != null)
                      Padding(
                        padding: EdgeInsets.only(left: 26 * k),
                        child: conflictBtn,
                      ),
                  ],
                )
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: 10 * k,
                  children: [
                    Expanded(child: infoRow),
                    if (conflictBtn != null) ...[
                      conflictBtn,
                      ExcludeSemantics(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: onOpenDetail,
                          child: Padding(
                            padding: EdgeInsets.symmetric(vertical: 8 * k),
                            child: TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
        ),
      ),
    );
  }
}
