// A3（单个共享文件夹详情页）、A4（写回记录明细与分页）与 A5（写回冲突处理页，RECOVERY_REQUIRED）。
// 詳情頁的「添加执行内核」：列出已登記、尚未授權的；沒有或要再添加時，直接生成配對碼或新建訪問凭据（pool_invite.dart）。
import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/paths.dart' show folderPlaceholder;
import '../../logic/pool.dart';
import '../../logic/servers.dart' show RemoteServer;
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show Disclosure, RadioDot, SegmentItem, Segmented, cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import '../../ui/sheet.dart' show showSheet;
import '../../ui/ui_scale.dart';
import '../directory_picker.dart';
import 'parts.dart';
import 'pool_diff.dart';
import 'pool_invite.dart';
import 'pool_parts.dart';
import 'settings.dart';

/// A3：單個共享文件夾詳情頁（含授權管理、暫停／恢復、重新關聯、重建歷史、停止共享、寫回紀錄分頁）。
class PoolShareDetailPage extends StatefulWidget {
  const PoolShareDetailPage({
    super.key,
    required this.shareId,
    this.initialShare,
    this.initialPeers = const [],
    this.initialBanner,
    this.takeConflict,
    this.onChanged,
  });

  final String shareId;
  final PoolShare? initialShare;
  final List<PoolPeer> initialPeers;
  final String? initialBanner;

  /// 點停止寫回的通知進來：第一次讀到共享時問一次，回 true 而且有待處理的寫回衝突就接著打開處理頁。「問過了」由推入這一頁
  /// 的地方記著：電腦上從處理頁返回時，這一頁會重新建立。
  final bool Function()? takeConflict;
  final VoidCallback? onChanged;

  @override
  State<PoolShareDetailPage> createState() => _PoolShareDetailPageState();
}

class _PoolShareDetailPageState extends State<PoolShareDetailPage> {
  PoolShare? _share;
  var _writable = false;
  var _loading = true;
  String? _error;

  var _peers = <PoolPeer>[];
  var _transactions = <PoolTransaction>[];
  String? _nextBefore;
  var _loadingMore = false;

  // 展開中的寫回紀錄明細（txId → 載入中／錯誤／詳情）
  final _expandedTx = <String>{};
  final _txDetails = <String, PoolTransaction>{};
  final _txLoading = <String>{};
  final _txErrors = <String, String>{};
  String? _clearingArtifactsTx;
  String? _confirmClearTx;
  String? _retryingAbandonTx;

  // 操作狀態與反饋
  String? _banner;
  var _bannerTone = MetricTone.success;
  var _busy = false;
  String? _actionError;

  // 暫停確認、開啟 .gitignore 確認、撤銷單台對端確認、新增對端面板、重新關聯面板
  var _askingPause = false;
  var _askingEnableGitignore = false;
  String? _revokingPeer;
  var _addingPeer = false;
  var _relinking = false;
  final _relinkPath = TextEditingController();
  final _relinkFocus = FocusNode();
  final _rebuildKey = GlobalKey<DangerActionState>();
  var _relinkBrowsing = false;
  String? _relinkConfirmMessage;
  String? _relinkError;
  var _copiedPath = false;
  var _copiedId = false;
  Timer? _copyTimer;

  ServerSpace? _boundSpace;
  SettingsController? _controller;
  Api? _boundApi;

  void _onPoolMessage(Map<String, dynamic> message) {
    final event = PoolEvent.fromMessage(message);
    if (event == null) return;
    if (event.refresh || event.shareId == widget.shareId) {
      unawaited(_load(silent: true));
    }
  }

  Map<String, PoolPeer> get _peersById => {for (final peer in _peers) peer.backendId: peer};

  @override
  void initState() {
    super.initState();
    _share = widget.initialShare;
    _peers = widget.initialPeers;
    if (widget.initialBanner != null) {
      _banner = widget.initialBanner;
      _bannerTone = MetricTone.success;
    }
  }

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
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _boundSpace?.unlisten(_onPoolMessage);
    _copyTimer?.cancel();
    _relinkPath.dispose();
    _relinkFocus.dispose();
    super.dispose();
  }

  PoolApi get _poolApi => PoolApi(_boundApi ?? SettingsScope.of(context).scopedApi);

  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final detail = await _poolApi.getShare(widget.shareId);
      final peers = await _poolApi.listPeers().catchError((_) => _peers);
      final txPage = await _poolApi
          .listTransactions(widget.shareId, limit: 20)
          .catchError((_) => PoolTxPage(transactions: detail.transactions));
      if (!mounted) return;
      setState(() {
        _share = detail.share;
        _writable = detail.writable && !(_controller?.viewingRelay ?? false);
        _peers = peers;
        _transactions = txPage.transactions;
        _nextBefore = txPage.nextBefore;
        _loading = false;
        _error = null;
      });
      final share = detail.share;
      if ((widget.takeConflict?.call() ?? false) && share.isBlocked && share.blockedTx != null) {
        _openConflict(context, share, share.blockedTx!);
      }
    } catch (error) {
      if (!mounted) return;
      if (!silent) {
        setState(() {
          _loading = false;
          _error = error.toString();
        });
      }
    }
  }

  Future<void> _loadMoreTx() async {
    final before = _nextBefore;
    if (_loadingMore || before == null) return;
    setState(() => _loadingMore = true);
    try {
      final page = await _poolApi.listTransactions(widget.shareId, before: before, limit: 20);
      if (!mounted) return;
      final existingIds = {for (final tx in _transactions) tx.id};
      setState(() {
        _transactions = [
          ..._transactions,
          for (final tx in page.transactions)
            if (!existingIds.contains(tx.id)) tx,
        ];
        _nextBefore = page.nextBefore;
        _loadingMore = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadingMore = false;
        _actionError = '无法加载更多写回记录：$error';
      });
    }
  }

  Future<void> _toggleTx(PoolTransaction tx) async {
    if (_expandedTx.contains(tx.id)) {
      setState(() => _expandedTx.remove(tx.id));
      return;
    }
    setState(() {
      _expandedTx.add(tx.id);
      _txLoading.add(tx.id);
      _txErrors.remove(tx.id);
    });
    try {
      final detail = await _poolApi.getTransaction(widget.shareId, tx.id);
      if (!mounted) return;
      setState(() {
        _txDetails[tx.id] = detail;
        _txLoading.remove(tx.id);
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _txErrors[tx.id] = error.toString();
        _txLoading.remove(tx.id);
      });
    }
  }

  Future<void> _clearTxArtifacts(String txId) async {
    if (_clearingArtifactsTx != null) return;
    setState(() {
      _clearingArtifactsTx = txId;
      _actionError = null;
    });
    try {
      await _poolApi.clearArtifacts(widget.shareId, txId);
      final refreshed = await _poolApi.getTransaction(widget.shareId, txId);
      if (!mounted) return;
      setState(() {
        _txDetails[txId] = refreshed;
        _clearingArtifactsTx = null;
        _confirmClearTx = null;
        _banner = '已清除该笔记录的恢复文件';
        _bannerTone = MetricTone.success;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _clearingArtifactsTx = null;
        _actionError = error.toString();
      });
    }
  }

  Future<void> _retryTxAbandon(String txId, String abandonSeen) async {
    if (_retryingAbandonTx != null || !_writable) return;
    setState(() {
      _retryingAbandonTx = txId;
      _actionError = null;
    });
    try {
      await _poolApi.abandonTransaction(widget.shareId, txId, seen: abandonSeen);
      final refreshed = await _poolApi.getTransaction(widget.shareId, txId);
      if (!mounted) return;
      setState(() {
        _txDetails[txId] = refreshed;
        _retryingAbandonTx = null;
        _banner = '已完成放弃写回并恢复共享同步';
        _bannerTone = MetricTone.success;
      });
      unawaited(_load(silent: true));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _retryingAbandonTx = null;
        _actionError = error is ApiError ? error.message : error.toString();
      });
      unawaited(_load(silent: true));
    }
  }

  void _copy(String text, {required bool isPath}) {
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    _copyTimer?.cancel();
    setState(() {
      _copiedPath = isPath;
      _copiedId = !isPath;
    });
    _copyTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) {
        setState(() {
          _copiedPath = false;
          _copiedId = false;
        });
      }
    });
  }

  Future<void> _rename(String nextName) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final updated = await _poolApi.patchShare(widget.shareId, name: nextName);
      if (!mounted) return;
      setState(() {
        _share = updated;
        _busy = false;
        _banner = '已保存显示名称';
        _bannerTone = MetricTone.success;
      });
      widget.onChanged?.call();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _actionError = '保存失败：$error';
      });
    }
  }

  Future<void> _setState(String nextState) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final updated = await _poolApi.patchShare(widget.shareId, state: nextState);
      if (!mounted) return;
      setState(() {
        _share = updated;
        _busy = false;
        _askingPause = false;
        _banner = nextState == 'paused' ? '已暂停共享，已中止正在进行的传输' : '已恢复共享';
        _bannerTone = MetricTone.success;
      });
      widget.onChanged?.call();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _actionError = error.toString();
      });
    }
  }

  Future<void> _submitRelink({bool confirm = false}) async {
    final targetPath = _relinkPath.text.trim();
    if (targetPath.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _relinkError = null;
      if (!confirm) _relinkConfirmMessage = null;
    });
    try {
      final updated = await _poolApi.patchShare(widget.shareId, path: targetPath, confirm: confirm ? true : null);
      if (!mounted) return;
      setState(() {
        _share = updated;
        _busy = false;
        _relinking = false;
        _relinkBrowsing = false;
        _relinkConfirmMessage = null;
        _relinkError = null;
        _banner = '已重新关联目录并更新快照';
        _bannerTone = MetricTone.success;
      });
      widget.onChanged?.call();
    } on ApiError catch (error) {
      if (!mounted) return;
      if (error.status == 409 && error.code == 'confirm_required') {
        setState(() {
          _busy = false;
          _relinkConfirmMessage = error.message;
        });
        return;
      }
      setState(() {
        _busy = false;
        _relinkError = error.message;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _relinkError = error.toString();
      });
    }
  }

  Future<void> _revokePeer(String backendId) async {
    final share = _share;
    if (share == null || _busy) return;
    final next = [
      for (final id in share.peers)
        if (id != backendId) id,
    ];
    final peerName = poolPeerName(backendId, _peersById);
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final updated = await _poolApi.patchShare(widget.shareId, peers: next);
      if (!mounted) return;
      setState(() {
        _share = updated;
        _busy = false;
        _revokingPeer = null;
        _banner = '已撤销「$peerName」的访问';
        _bannerTone = MetricTone.success;
      });
      widget.onChanged?.call();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _actionError = error.toString();
      });
    }
  }

  /// 等對方登記時只重讀已登記的執行內核（不轉圈，讀不到時保留原本的清單）。
  Future<void> _reloadPeers() async {
    final peers = await _poolApi.listPeers();
    if (!mounted) return;
    setState(() => _peers = peers);
  }

  Future<void> _onOutboundConnected(RemoteServer _) async {
    await _reloadPeers();
  }

  Future<void> _addPeer(String backendId) async {
    final share = _share;
    if (share == null || _busy) return;
    if (share.peers.contains(backendId)) return;
    final next = [...share.peers, backendId];
    final peerName = poolPeerName(backendId, _peersById);
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final updated = await _poolApi.patchShare(widget.shareId, peers: next);
      if (!mounted) return;
      setState(() {
        _share = updated;
        _busy = false;
        _addingPeer = false;
        _banner = '已授权「$peerName」访问此共享文件夹';
        _bannerTone = MetricTone.success;
      });
      widget.onChanged?.call();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _actionError = error.toString();
      });
    }
  }

  Future<void> _setUseGitignore(bool next) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final updated = await _poolApi.patchShare(widget.shareId, useGitignore: next);
      if (!mounted) return;
      setState(() {
        _share = updated;
        _busy = false;
        _askingEnableGitignore = false;
        _banner = next
            ? '已开启按 .gitignore 排除。新规则仅对之后的快照生效，对方副本中新被排除的文件将在下次拉取时移除，不会撤回已进入共享历史的文件。'
            : '已关闭按 .gitignore 排除。规则变更将在下次快照时生效。';
        _bannerTone = MetricTone.neutral;
      });
      widget.onChanged?.call();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _actionError = '保存失败：$error';
      });
    }
  }

  void _openEditExcludes(BuildContext context, PoolShare share) {
    final wasGitignore = share.useGitignore;
    unawaited(
      openLevel(
        context,
        title: '编辑排除规则',
        back: share.name,
        builder: (_) => _PoolExcludesPage(
          share: share,
          onSaved: (updated) {
            if (!mounted) return;
            final enabledGitignore = !wasGitignore && updated.useGitignore;
            setState(() {
              _share = updated;
              _askingEnableGitignore = false;
              _banner = enabledGitignore
                  ? '已保存排除规则并开启按 .gitignore 排除。新规则仅对之后的快照生效，对方副本中新被排除的文件将在下次拉取时移除，不会撤回已进入共享历史的文件。'
                  : '已保存排除规则。新规则仅对之后的快照生效，不会撤回已进入共享历史的文件。';
              _bannerTone = MetricTone.neutral;
            });
            widget.onChanged?.call();
          },
        ),
      ),
    );
  }

  void _openConflict(BuildContext context, PoolShare share, String txId) {
    unawaited(
      openLevel(
        context,
        title: '处理写回冲突',
        back: share.name,
        builder: (_) => PoolConflictPage(
          shareId: share.id,
          shareName: share.name,
          txId: txId,
          peersById: _peersById,
          onResolved: (banner) {
            if (!mounted) return;
            setState(() {
              _banner = banner;
              _bannerTone = MetricTone.success;
            });
            unawaited(_load(silent: true));
            widget.onChanged?.call();
          },
        ),
      ),
    );
  }

  Future<void> _rebuild() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final rebuilt = await _poolApi.rebuildShare(widget.shareId);
      if (!mounted) return;
      _rebuildKey.currentState?.closeConfirm();
      setState(() {
        _share = rebuilt;
        _busy = false;
        _banner = '已重建共享历史（第 ${rebuilt.epoch} 代）。对方已有副本需重新取得。';
        _bannerTone = MetricTone.success;
      });
      widget.onChanged?.call();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _actionError = error.toString();
      });
    }
  }

  Future<void> _stopShare() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      await _poolApi.deleteShare(widget.shareId);
      if (!mounted) return;
      widget.onChanged?.call();
      closeLevel(context);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _actionError = error.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final controller = SettingsScope.maybeOf(context);
    final share = _share;

    Widget wrap(Widget child) => SplitLevels.of(context) == null ? SettingsScroll(child: child) : child;

    if (_loading && share == null) {
      return wrap(
        Padding(
          padding: EdgeInsets.symmetric(vertical: 40 * k),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 10 * k,
            children: [
              Spinner(size: 16 * k, color: c.mutedFg),
              Text('正在读取目录详情…', style: settingsNoteStyle(c)),
            ],
          ),
        ),
      );
    }
    if (_error != null && share == null) {
      return wrap(
        PoolNoticeBanner(
          tone: MetricTone.destructive,
          icon: TapIcon.circleAlert,
          title: '无法读取共享详情',
          body: _error!,
          trailing: TapButton(label: '重试', small: true, onPressed: _load),
        ),
      );
    }
    if (share == null) return wrap(const SettingsEmpty('找不到该共享文件夹。', inCard: false));

    final peersById = _peersById;
    final availableToAdd = [
      for (final peer in _peers)
        if (peer.serverId != null &&
            (peer.backendId.isEmpty || !share.peers.contains(peer.backendId)) &&
            !share.peers.contains(peer.serverId))
          peer,
    ];
    final legacyAvailableToAdd = [
      for (final peer in _peers)
        if (peer.serverId == null && peer.backendId.isNotEmpty && !share.peers.contains(peer.backendId)) peer,
    ];
    final existingBackendIds = {
      for (final peer in _peers)
        if (peer.serverId != null && peer.backendId.isNotEmpty) peer.backendId,
    };
    final scopedBackendId = controller?.scopedInfo?.backendId;
    final serverId = scopedBackendId != null && scopedBackendId.isNotEmpty ? scopedBackendId : 'local';

    return wrap(
      SettingsSections(
        children: [
          if (_banner != null)
            PoolNoticeBanner(
              tone: _bannerTone,
              icon: switch (_bannerTone) {
                MetricTone.success => TapIcon.check,
                MetricTone.warning => TapIcon.triangleAlert,
                MetricTone.destructive => TapIcon.circleAlert,
                _ => TapIcon.info,
              },
              body: _banner!,
            ),
          if (!_writable)
            PoolNoticeBanner(
              tone: MetricTone.brand,
              icon: TapIcon.info,
              body: controller != null && controller.viewingRelay && controller.viewedName != null
                  ? '正在通过中转查看「${controller.viewedName}」的共享文件夹。修改设置、撤销访问与处理冲突请直接连接该执行内核。'
                  : '仅直接连接该执行内核时可管理共享文件夹，当前为只读查看。',
            ),
          if (share.isBlocked)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.triangleAlert,
              title: '写回已停止 · 共享文件夹已封锁',
              body: '存在待处理的写回冲突，已暂停全部拉取与推送。处理完成前对方无法连接此文件夹。',
              trailing: share.blockedTx != null
                  ? TapButton(
                      label: _writable ? '处理冲突' : '查看冲突详情',
                      primary: _writable,
                      small: true,
                      onPressed: () => _openConflict(context, share, share.blockedTx!),
                    )
                  : null,
            ),
          if (share.isMissing)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.triangleAlert,
              title: '找不到共享的目录',
              body: '本机路径不存在或目录身份已变化，已暂停同步。请重新关联本机目录以恢复共享。',
              trailing: _writable
                  ? TapButton(
                      label: '重新关联目录',
                      primary: true,
                      small: true,
                      onPressed: () => setState(() {
                        _relinking = true;
                        _relinkPath.text = share.path;
                        _relinkConfirmMessage = null;
                        _relinkError = null;
                      }),
                    )
                  : null,
            ),
          if (share.isSourcePaused)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.triangleAlert,
              title: isPoolSyncPausedNoGit(share.syncState)
                  ? '未找到原 Git 仓库，已暂停同步'
                  : poolSourcePausedText(
                      controller?.viewedName ?? '',
                      localOwner: (controller?.viewedName?.trim() ?? '').isEmpty,
                      syncState: share.syncState,
                    ),
              body: switch (share.syncState) {
                'paused_no_git' =>
                  '共享的文件夹原来由 Git 管理，现在找不到 .git。放回 .git 后将自动恢复同步；如果不再使用 Git，请重建共享历史，对方需要重新取得副本，原有副本会保留。',
                'paused_rebase' => '本机文件夹正在执行变基（rebase），当前不在任何分支上，已暂停拉取与推送。完成或中止变基并切回分支后将自动恢复同步。',
                'paused_detached' => '本机文件夹当前处于游离状态（detached HEAD），不在任何分支上，已暂停拉取与推送。切回分支后将自动恢复同步。',
                _ => '已暂停同步，拉取与推送暂不可用。恢复后将自动继续同步。',
              },
              trailing: _writable && isPoolSyncPausedNoGit(share.syncState) && !share.isBlocked && !share.isMissing
                  ? TapButton(
                      label: _busy ? '正在重建…' : '重建共享历史',
                      small: true,
                      onPressed: _busy ? null : () => _rebuildKey.currentState?.openConfirm(),
                    )
                  : null,
            ),
          if (_actionError != null) FormError(_actionError!),

          // 基本信息卡
          SettingsSection(
            title: '基本信息',
            children: [
              FactRow(
                label: '当前状态',
                child: PoolSharePill(state: share.state),
              ),
              if (share.isSourcePaused)
                FactRow(
                  label: '当前分支',
                  child: Text(
                    isPoolSyncPausedNoGit(share.syncState)
                        ? '未找到原 Git 仓库（已暂停同步）'
                        : isPoolSyncPausedDetachedOrRebase(share.syncState)
                        ? '不在任何分支上（已暂停同步）'
                        : '已暂停同步',
                    style: TapText.sans(12.0714, height: 18.0, color: c.warning),
                  ),
                )
              else if (share.branch != null && share.branch!.isNotEmpty)
                FactRow(
                  label: '当前分支',
                  child: PoolBranchBadge(branch: share.branch, versioned: share.versioned, compact: false),
                ),
              if (!_writable) FactRow(label: '显示名称', value: share.name),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 8 * k,
                  children: [
                    Row(
                      spacing: 8 * k,
                      children: [
                        Text(
                          '本机路径',
                          style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                        ),
                        const Spacer(),
                        TapButton(
                          label: _copiedPath ? '已复制' : '复制',
                          small: true,
                          onPressed: () => _copy(share.path, isPath: true),
                        ),
                        if (_writable && !share.isBlocked)
                          TapButton(
                            label: _relinking ? '取消关联' : '重新关联…',
                            small: true,
                            onPressed: _busy
                                ? null
                                : () => setState(() {
                                    _relinking = !_relinking;
                                    if (_relinking) {
                                      _relinkPath.text = share.path;
                                      _relinkConfirmMessage = null;
                                      _relinkError = null;
                                    }
                                  }),
                          ),
                      ],
                    ),
                    Text(share.path, style: TapText.mono(12.0, height: 18.0, color: c.fg2)),
                    if (_relinking && _writable) ...[
                      Row(
                        spacing: 8 * k,
                        children: [
                          Expanded(
                            child: Semantics(
                              label: '重新关联的本机路径',
                              child: FieldBox(
                                controller: _relinkPath,
                                focus: _relinkFocus,
                                mono: true,
                                placeholder: folderPlaceholder(controller?.scopedInfo?.os),
                              ),
                            ),
                          ),
                          TapButton(
                            label: _relinkBrowsing ? '收起' : '浏览…',
                            small: true,
                            onPressed: () => setState(() => _relinkBrowsing = !_relinkBrowsing),
                          ),
                        ],
                      ),
                      if (_relinkBrowsing)
                        Container(
                          padding: EdgeInsets.all(10 * k),
                          decoration: BoxDecoration(
                            color: c.bg,
                            border: Border.all(color: c.border, width: k),
                            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                          ),
                          child: DirectoryPicker(
                            api: _boundApi ?? controller!.scopedApi,
                            controller: _relinkPath,
                            exclude: const [],
                            label: '选择要关联的本机目录',
                            onChange: (picked) {
                              if (_relinkPath.text != picked) _relinkPath.text = picked;
                            },
                          ),
                        ),
                      if (_relinkError != null) FormError(_relinkError!),
                      if (_relinkConfirmMessage != null)
                        Container(
                          padding: EdgeInsets.all(12 * k),
                          decoration: BoxDecoration(
                            color: mix(c.warning, 0.08, c.panelBg, space: MixSpace.oklab),
                            border: Border.all(
                              color: mix(c.warning, 0.4, c.border, space: MixSpace.oklab),
                              width: k,
                            ),
                            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 10 * k,
                            children: [
                              Text(_relinkConfirmMessage!, style: TapText.sans(12.0714, height: 18.0, color: c.fg)),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.end,
                                spacing: 8 * k,
                                children: [
                                  TapButton(
                                    label: '取消',
                                    small: true,
                                    onPressed: _busy ? null : () => setState(() => _relinkConfirmMessage = null),
                                  ),
                                  ArmedDangerButton(
                                    label: '确认以此目录为准',
                                    onPressed: _busy ? null : () => _submitRelink(confirm: true),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        )
                      else
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          spacing: 8 * k,
                          children: [
                            TapButton(
                              label: '取消',
                              small: true,
                              onPressed: _busy ? null : () => setState(() => _relinking = false),
                            ),
                            TapButton(
                              label: _busy ? '正在关联…' : '保存路径',
                              primary: true,
                              small: true,
                              onPressed: _busy || _relinkPath.text.trim().isEmpty ? null : () => _submitRelink(),
                            ),
                          ],
                        ),
                    ],
                  ],
                ),
              ),
              FactRow(
                label: '最新快照',
                value: share.head == null
                    ? '尚无快照'
                    : '${shortCommit(share.head)} · 更新于 ${formatPoolTime(share.updatedAt)}',
                mono: share.head != null,
              ),
              if (share.appliedCommit != null && share.appliedCommit != share.head)
                FactRow(label: '已写回提交', value: shortCommit(share.appliedCommit), mono: true),
              FactRow(label: '历史世代', value: '第 ${share.epoch} 代'),
              if (_writable)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                  child: RenameForm(
                    label: '显示名称',
                    value: share.name,
                    limit: poolShareNameMax,
                    busy: _busy,
                    onSave: _rename,
                  ),
                ),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
                child: PoolFold(
                  title: '技术信息',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 8 * k,
                    children: [
                      Row(
                        spacing: 8 * k,
                        children: [
                          Expanded(
                            child: Text('共享标识：${share.id}', style: TapText.mono(11.6071, height: 17.0, color: c.fg2)),
                          ),
                          TapButton(
                            label: _copiedId ? '已复制' : '复制',
                            small: true,
                            onPressed: () => _copy(share.id, isPath: false),
                          ),
                        ],
                      ),
                      Text(
                        '访问地址格式：tap-pool://$serverId/${share.id}',
                        style: TapText.mono(11.6071, height: 17.0, color: c.mutedFg),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),

          // 狀態控制（暫停／恢復）
          if (_writable && (share.isActive || share.isPaused))
            SettingsSection(
              title: '共享状态',
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 10 * k,
                    children: [
                      if (share.isPaused)
                        Row(
                          spacing: 10 * k,
                          children: [
                            Expanded(
                              child: Text(
                                '当前已暂停共享，所有拉取与推送均已拒绝。',
                                style: TapText.sans(12.0714, height: 18.0, color: c.fg2),
                              ),
                            ),
                            TapButton(
                              label: _busy ? '正在恢复…' : '恢复共享',
                              primary: true,
                              small: true,
                              onPressed: _busy ? null : () => _setState('active'),
                            ),
                          ],
                        )
                      else if (_askingPause)
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 10 * k,
                          children: [
                            Text(
                              '暂停后将中止正在进行的拉取并拒绝对方新的连接。本机目录文件不受影响；已经复制到其他执行内核的数据无法收回。',
                              style: TapText.sans(12.0714, height: 18.0, color: c.fg),
                            ),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              spacing: 8 * k,
                              children: [
                                TapButton(
                                  label: '取消',
                                  small: true,
                                  onPressed: _busy ? null : () => setState(() => _askingPause = false),
                                ),
                                TapButton(
                                  label: _busy ? '正在暂停…' : '确认暂停共享',
                                  primary: true,
                                  small: true,
                                  onPressed: _busy ? null : () => _setState('paused'),
                                ),
                              ],
                            ),
                          ],
                        )
                      else
                        Row(
                          spacing: 10 * k,
                          children: [
                            Expanded(
                              child: Text(
                                '临时停止对外提供此共享文件夹，随时可恢复。',
                                style: TapText.sans(12.0714, height: 18.0, color: c.fg2),
                              ),
                            ),
                            TapButton(
                              label: '暂停共享…',
                              small: true,
                              onPressed: _busy ? null : () => setState(() => _askingPause = true),
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
              ],
            ),

          // 已授權的執行內核卡
          SettingsSection(
            title: '已授权的执行内核（${share.peers.length}）',
            children: [
              if (share.peers.isEmpty)
                const SettingsEmptyState('尚未授权任何执行内核', icon: TapIcon.server)
              else
                for (final backendId in share.peers)
                  _PeerGrantRow(
                    backendId: backendId,
                    peer: peersById[backendId],
                    shareName: share.name,
                    writable: _writable,
                    busy: _busy,
                    confirming: _revokingPeer == backendId,
                    onAskRevoke: () => setState(() => _revokingPeer = backendId),
                    onCancelRevoke: () => setState(() => _revokingPeer = null),
                    onConfirmRevoke: () => _revokePeer(backendId),
                  ),
              if (_writable) ...[
                if (_addingPeer)
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 12 * k,
                      children: [
                        for (final peer in availableToAdd)
                          Row(
                            spacing: 8 * k,
                            children: [
                              TapIconView(TapIcon.server, size: 15 * k, color: c.mutedFg),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  spacing: 2 * k,
                                  children: [
                                    Row(
                                      spacing: 6 * k,
                                      children: [
                                        Flexible(
                                          child: Text(
                                            peer.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TapText.sans(12.5357, height: 18.8036, color: c.fg),
                                          ),
                                        ),
                                        MetricPill(
                                          text: peer.connected ? '已连接' : '连接已断开',
                                          tone: peer.connected ? MetricTone.success : MetricTone.neutral,
                                          dot: peer.connected,
                                          compact: true,
                                        ),
                                        if (peer.reverseCapable)
                                          const MetricPill(text: '反向通道', tone: MetricTone.brand, compact: true),
                                      ],
                                    ),
                                    if (peer.backendId.isEmpty)
                                      Text(
                                        '远程内核当前离线，恢复连接后可授权',
                                        style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                                      )
                                    else if (peer.serverId != null && !peer.reverseCapable)
                                      Text(
                                        '需升级远程内核以支持反向同步通道',
                                        style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                                      ),
                                  ],
                                ),
                              ),
                              TapButton(
                                label: '授权',
                                small: true,
                                primary: true,
                                onPressed:
                                    _busy ||
                                        peer.backendId.isEmpty ||
                                        (peer.serverId != null && !peer.reverseCapable && !peer.deviceValid)
                                    ? null
                                    : () => _addPeer(peer.backendId),
                              ),
                            ],
                          ),
                        PoolOutboundConnect(
                          key: const ValueKey('pool-outbound-connect'),
                          title: availableToAdd.isEmpty ? '连接新的远程执行内核' : '连接其他远程执行内核',
                          onConnected: _onOutboundConnected,
                          nextStep: '点击上方「授权」即可访问此共享文件夹。',
                          boxed: false,
                          existingBackendIds: existingBackendIds,
                          showLegacyFold: true,
                          legacyExtra: legacyAvailableToAdd.isEmpty
                              ? null
                              : Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  spacing: 8 * k,
                                  children: [
                                    for (final peer in legacyAvailableToAdd)
                                      Row(
                                        spacing: 8 * k,
                                        children: [
                                          TapIconView(TapIcon.server, size: 15 * k, color: c.mutedFg),
                                          Expanded(
                                            child: Row(
                                              spacing: 6 * k,
                                              children: [
                                                Flexible(
                                                  child: Text(
                                                    peer.name,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TapText.sans(12.5357, height: 18.8036, color: c.fg),
                                                  ),
                                                ),
                                                const MetricPill(
                                                  text: '旧版被动连入',
                                                  tone: MetricTone.neutral,
                                                  compact: true,
                                                ),
                                              ],
                                            ),
                                          ),
                                          TapButton(
                                            label: '授权',
                                            small: true,
                                            primary: true,
                                            onPressed: _busy || !peer.deviceValid
                                                ? null
                                                : () => _addPeer(peer.backendId),
                                          ),
                                        ],
                                      ),
                                  ],
                                ),
                          legacyPeers: _peers,
                          onLegacyRefresh: _reloadPeers,
                          legacyNextStep: '点击「授权」即可访问此共享文件夹。',
                        ),
                        Align(
                          alignment: Alignment.centerRight,
                          child: TapButton(
                            label: '收起',
                            small: true,
                            onPressed: () => setState(() => _addingPeer = false),
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  SettingsEntry(
                    icon: TapIcon.plus,
                    title: '添加执行内核',
                    meta: availableToAdd.isEmpty ? const ['本机主动连接远程内核'] : ['可选 ${availableToAdd.length} 台'],
                    onTap: () => setState(() => _addingPeer = true),
                  ),
              ],
            ],
          ),

          // 排除規則卡
          SettingsSection(
            title: '排除规则',
            note: '始终排除任何层级的 .git/、符号链接、子模块与 .gitmodules。',
            children: [
              SettingSwitch(
                title: poolGitignoreSwitchTitle,
                note: poolGitignoreSwitchNote,
                value: share.useGitignore,
                onChanged: _writable && !share.isBlocked && !_busy
                    ? (next) {
                        if (next && !share.useGitignore) {
                          setState(() {
                            _askingEnableGitignore = true;
                            _actionError = null;
                          });
                        } else if (!next && _askingEnableGitignore) {
                          setState(() => _askingEnableGitignore = false);
                        } else if (next != share.useGitignore) {
                          unawaited(_setUseGitignore(next));
                        }
                      }
                    : null,
              ),
              if (_askingEnableGitignore && _writable && !share.isBlocked && !share.useGitignore)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 10 * k,
                    children: [
                      Text(poolGitignoreEnableConfirm, style: TapText.sans(12.0714, height: 18.0, color: c.fg)),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        spacing: 8 * k,
                        children: [
                          TapButton(
                            label: '取消',
                            small: true,
                            onPressed: _busy ? null : () => setState(() => _askingEnableGitignore = false),
                          ),
                          TapButton(
                            label: _busy ? '正在开启…' : '确认开启',
                            primary: true,
                            small: true,
                            onPressed: _busy ? null : () => _setUseGitignore(true),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              SettingRow(
                title: share.excludes.isEmpty
                    ? (share.useGitignore ? '未配置自定义排除规则' : '仅使用默认安全排除规则')
                    : '已配置 ${share.excludes.length} 条排除规则',
                note: share.excludes.isEmpty
                    ? null
                    : share.excludes.take(5).join(' · ') +
                          (share.excludes.length > 5 ? ' 等 ${share.excludes.length} 条' : ''),
                trailing: _writable && !share.isBlocked
                    ? TapButton(label: '编辑排除规则', small: true, onPressed: () => _openEditExcludes(context, share))
                    : null,
              ),
            ],
          ),

          // 寫回紀錄卡（A4）
          SettingsSection(
            title: '写回记录',
            children: [
              if (_transactions.isEmpty)
                const SettingsEmptyState('尚未收到来自其他执行内核的推送记录')
              else
                for (final tx in _transactions)
                  _TransactionRow(
                    tx: tx,
                    detail: _txDetails[tx.id],
                    expanded: _expandedTx.contains(tx.id),
                    loading: _txLoading.contains(tx.id),
                    error: _txErrors[tx.id],
                    peerName: poolPeerName(tx.backendId, peersById),
                    writable: _writable,
                    clearing: _clearingArtifactsTx == tx.id,
                    confirmClear: _confirmClearTx == tx.id,
                    retryingAbandon: _retryingAbandonTx == tx.id,
                    onToggle: () => _toggleTx(tx),
                    onOpenConflict: () => _openConflict(context, share, tx.id),
                    onAskClear: () => setState(() => _confirmClearTx = tx.id),
                    onCancelClear: () => setState(() => _confirmClearTx = null),
                    onConfirmClear: () => _clearTxArtifacts(tx.id),
                    onRetryAbandon: (seen) => unawaited(_retryTxAbandon(tx.id, seen)),
                  ),
              if (_nextBefore != null)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
                  child: Align(
                    alignment: Alignment.center,
                    child: TapButton(
                      label: _loadingMore ? '正在加载…' : '加载更多记录',
                      small: true,
                      onPressed: _loadingMore ? null : _loadMoreTx,
                    ),
                  ),
                ),
            ],
          ),

          // 危險操作區
          if (_writable)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10 * k,
              children: [
                if (share.isBlocked || share.isMissing)
                  Padding(
                    padding: EdgeInsets.only(top: 6 * k),
                    child: Text(
                      share.isBlocked ? '请先处理写回冲突，再执行重建历史或停止共享。' : '目录缺失时请先重新关联目录，再执行重建历史。',
                      style: settingsNoteStyle(c),
                    ),
                  ),
                if (!share.isBlocked && !share.isMissing)
                  DangerAction(
                    key: _rebuildKey,
                    label: _busy ? '正在重建…' : '重建共享历史',
                    confirm: '将清空此目录的影子仓库历史，并按当前排除规则重新生成唯一初始快照。对方已有本地副本需重新取得；已经复制到其他执行内核的数据无法收回，如涉及敏感信息请先更换对应密钥。本机目录文件与原有 Git 仓库不受影响。',
                    busy: _busy,
                    onConfirm: _rebuild,
                  ),
                if (!share.isBlocked)
                  DangerAction(
                    label: _busy ? '正在停止…' : '停止共享',
                    confirm: '将撤销全部已授权执行内核的访问、中止正在进行的同步并清除影子仓库。本机目录文件与原有 Git 仓库完全保留；对方机器上已复制的本地副本不会被删除。',
                    busy: _busy,
                    onConfirm: _stopShare,
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _PeerGrantRow extends StatelessWidget {
  const _PeerGrantRow({
    required this.backendId,
    required this.peer,
    required this.shareName,
    required this.writable,
    required this.busy,
    required this.confirming,
    required this.onAskRevoke,
    required this.onCancelRevoke,
    required this.onConfirmRevoke,
  });

  final String backendId;
  final PoolPeer? peer;
  final String shareName;
  final bool writable;
  final bool busy;
  final bool confirming;
  final VoidCallback onAskRevoke;
  final VoidCallback onCancelRevoke;
  final VoidCallback onConfirmRevoke;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final name = peer?.name.trim().isNotEmpty == true ? peer!.name.trim() : backendId;
    final meta = <String>[
      if (peer == null)
        '最近未连接'
      else if (peer!.reverseCapable)
        (peer!.connected ? '已连接 · 反向同步通道' : '连接已断开 · 反向同步通道')
      else if (!peer!.deviceValid)
        '凭据已失效'
      else
        '最近连接：${formatPoolTime(peer!.seenAt)}',
      if (peer != null && peer!.version.isNotEmpty) peer!.version,
    ];
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Row(
            spacing: 10 * k,
            children: [
              TapIconView(TapIcon.server, size: 16 * k, color: c.mutedFg),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2 * k,
                  children: [
                    Text(
                      name,
                      style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                    ),
                    Text(meta.join(' · '), style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
                  ],
                ),
              ),
              if (writable && !confirming)
                Semantics(
                  label: '撤销 $name 对 $shareName 的访问',
                  child: TapButton(label: '撤销…', small: true, onPressed: busy ? null : onAskRevoke),
                ),
            ],
          ),
          if (confirming)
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
                    '撤销「$name」的访问？对应访问将立即失效，正在进行的拉取或推送会被中止；对方已复制到本地的副本不会被删除。',
                    style: TapText.sans(12.0714, height: 18.0, color: c.fg),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 8 * k,
                    children: [
                      TapButton(label: '取消', small: true, onPressed: busy ? null : onCancelRevoke),
                      ArmedDangerButton(label: '撤销访问', onPressed: busy ? null : onConfirmRevoke),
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

class _TransactionRow extends StatelessWidget {
  const _TransactionRow({
    required this.tx,
    required this.detail,
    required this.expanded,
    required this.loading,
    required this.error,
    required this.peerName,
    required this.writable,
    required this.clearing,
    required this.confirmClear,
    required this.retryingAbandon,
    required this.onToggle,
    required this.onOpenConflict,
    required this.onAskClear,
    required this.onCancelClear,
    required this.onConfirmClear,
    required this.onRetryAbandon,
  });

  final PoolTransaction tx;
  final PoolTransaction? detail;
  final bool expanded;
  final bool loading;
  final String? error;
  final String peerName;
  final bool writable;
  final bool clearing;
  final bool confirmClear;
  final bool retryingAbandon;
  final VoidCallback onToggle;
  final VoidCallback onOpenConflict;
  final VoidCallback onAskClear;
  final VoidCallback onCancelClear;
  final VoidCallback onConfirmClear;
  final ValueChanged<String> onRetryAbandon;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final commit = shortCommit(tx.newCommit);
    final effective = detail ?? tx;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          FocusTap(
            onTap: tx.isRecoveryRequired ? onOpenConflict : onToggle,
            radius: TapSizes.radiusSm * k,
            unit: k,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: tx.isRecoveryRequired ? onOpenConflict : onToggle,
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: UiScale.touchOf(context) ? 44 : 36 * k),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: 8 * k,
                  children: [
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
                                peerName,
                                style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                              ),
                              if (commit.isNotEmpty)
                                Text(commit, style: TapText.mono(11.6071, height: 17.0, color: c.mutedFg)),
                              PoolTxPill(state: tx.state),
                              if (tx.resolution != null)
                                MetricPill(
                                  text: poolResolutionLabel(tx.resolution!, peerName: peerName),
                                  tone: MetricTone.neutral,
                                  compact: true,
                                ),
                            ],
                          ),
                          Text(
                            [
                              formatPoolTime(tx.updatedAt > 0 ? tx.updatedAt : tx.createdAt),
                              if (tx.message != null && tx.message!.isNotEmpty) poolConflictReasonLabel(tx.message!),
                            ].join(' · '),
                            style: TapText.sans(
                              11.1429,
                              height: 16.5,
                              color: tx.state == 'aborted' ? c.destructive : c.mutedFg,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (tx.isRecoveryRequired)
                      TapButton(
                        label: writable ? '处理冲突' : '查看详情',
                        primary: writable,
                        small: true,
                        onPressed: onOpenConflict,
                      )
                    else
                      TapIconView(
                        expanded ? TapIcon.chevronDown : TapIcon.chevronRight,
                        size: 14 * k,
                        color: c.mutedFg,
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (expanded && !tx.isRecoveryRequired)
            Container(
              padding: EdgeInsets.all(10 * k),
              decoration: BoxDecoration(
                color: c.bg,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: loading
                  ? Row(
                      spacing: 8 * k,
                      children: [
                        Spinner(size: 13 * k, color: c.mutedFg),
                        Text('正在读取改动清单…', style: settingsNoteStyle(c)),
                      ],
                    )
                  : error != null
                  ? Row(
                      spacing: 8 * k,
                      children: [
                        Expanded(child: FormError('无法读取改动清单：$error')),
                        TapButton(label: '重试', small: true, onPressed: onToggle),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 8 * k,
                      children: [
                        if (effective.items.isEmpty)
                          Text('本次提交没有文件变动。', style: settingsNoteStyle(c))
                        else
                          for (final item in effective.items)
                            Row(
                              spacing: 6 * k,
                              children: [
                                MetricPill(text: item.changeLabel, tone: MetricTone.neutral, compact: true),
                                Expanded(
                                  child: Text(
                                    item.path,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.mono(11.6071, height: 17.0, color: c.fg),
                                  ),
                                ),
                              ],
                            ),
                        if (effective.skipped.isNotEmpty)
                          Text(
                            '未覆盖的本机文件：${effective.skipped.join('、')}',
                            style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                          ),
                        if (effective.isAbandoned &&
                            effective.abandonSeen != null &&
                            effective.abandonSeen!.trim().isNotEmpty)
                          PoolNoticeBanner(
                            tone: MetricTone.warning,
                            icon: TapIcon.triangleAlert,
                            body: '放弃写回尚未完成，请再试一次。',
                            trailing: writable
                                ? TapButton(
                                    label: retryingAbandon ? '正在完成…' : '放弃写回',
                                    primary: true,
                                    small: true,
                                    spin: retryingAbandon,
                                    onPressed: retryingAbandon ? null : () => onRetryAbandon(effective.abandonSeen!),
                                  )
                                : null,
                          ),
                        if (effective.leftovers != null && effective.leftovers!.isNotEmpty) ...[
                          Text(
                            '留在文件夹中的暂存文件',
                            style: TapText.sans(11.6071, height: 17.0, weight: FontWeight.w500, color: c.fg),
                          ),
                          for (final leftover in effective.leftovers!)
                            Text(leftover.describe(), style: TapText.sans(11.1429, height: 16.5, color: c.fg2)),
                        ],
                        if (effective.artifactsPath != null && effective.artifactsPath!.trim().isNotEmpty)
                          Text(
                            '备份位置：${effective.artifactsPath!.trim()}',
                            style: TapText.mono(11.1429, height: 16.5, color: c.mutedFg),
                          ),
                        if (effective.artifacts) ...[
                          Container(height: k, color: c.border),
                          if (confirmClear)
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 8 * k,
                              children: [
                                Text(
                                  '立即清除此次保留的备份与暂存恢复文件？清除后无法再从恢复目录找回被取代的内容，写回记录本身仍会保留。',
                                  style: TapText.sans(11.6071, height: 17.5, color: c.fg),
                                ),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  spacing: 8 * k,
                                  children: [
                                    TapButton(label: '取消', small: true, onPressed: clearing ? null : onCancelClear),
                                    ArmedDangerButton(
                                      label: clearing ? '正在清除…' : (effective.isAbandoned ? '清除备份' : '清除恢复文件'),
                                      onPressed: clearing ? null : onConfirmClear,
                                    ),
                                  ],
                                ),
                              ],
                            )
                          else
                            Row(
                              spacing: 8 * k,
                              children: [
                                Expanded(
                                  child: Text(
                                    effective.artifactsExpireAt != null
                                        ? (effective.isAbandoned
                                              ? '备份保留至 ${formatPoolTime(effective.artifactsExpireAt!)}'
                                              : '恢复文件保留至 ${formatPoolTime(effective.artifactsExpireAt!)}')
                                        : (effective.isAbandoned ? '保留有备份（最多 30 天）' : '保留有恢复文件（最多 30 天）'),
                                    style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                                  ),
                                ),
                                if (writable)
                                  TapButton(
                                    label: effective.isAbandoned ? '清除备份' : '提早清除恢复文件',
                                    small: true,
                                    onPressed: clearing ? null : onAskClear,
                                  ),
                              ],
                            ),
                        ],
                      ],
                    ),
            ),
        ],
      ),
    );
  }
}

/// 編輯排除規則子頁（A3 → 編輯排除規則）。
class _PoolExcludesPage extends StatefulWidget {
  const _PoolExcludesPage({required this.share, required this.onSaved});

  final PoolShare share;
  final ValueChanged<PoolShare> onSaved;

  @override
  State<_PoolExcludesPage> createState() => _PoolExcludesPageState();
}

class _PoolExcludesPageState extends State<_PoolExcludesPage> {
  late bool _useGitignore;
  late final Set<String> _presets;
  late final TextEditingController _custom;
  var _confirmingGitignore = false;
  var _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _useGitignore = widget.share.useGitignore;
    final split = splitPoolExcludes(widget.share.excludes);
    _presets = split.presets;
    _custom = TextEditingController(text: split.customText)..addListener(() => setState(() => _error = null));
  }

  @override
  void dispose() {
    _custom.dispose();
    super.dispose();
  }

  bool get _enablingGitignore => !widget.share.useGitignore && _useGitignore;

  Future<void> _save({bool confirmed = false}) async {
    final combined = combinePoolExcludes(presets: _presets, customText: _custom.text);
    if (combined.error != null) {
      setState(() => _error = combined.error);
      return;
    }
    if (_enablingGitignore && !confirmed) {
      setState(() => _confirmingGitignore = true);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final api = PoolApi(SettingsScope.of(context).scopedApi);
      final updated = await api.patchShare(widget.share.id, excludes: combined.rules, useGitignore: _useGitignore);
      if (!mounted) return;
      widget.onSaved(updated);
      closeLevel(context);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存失败：$error';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final combined = combinePoolExcludes(presets: _presets, customText: _custom.text);
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14 * k,
      children: [
        PoolExcludeEditor(
          useGitignore: _useGitignore,
          onToggleGitignore: (v) => setState(() {
            _useGitignore = v;
            if (!v) _confirmingGitignore = false;
          }),
          selectedPresets: _presets,
          onTogglePreset: (preset) => setState(() {
            if (_presets.contains(preset)) {
              _presets.remove(preset);
            } else {
              _presets.add(preset);
            }
          }),
          customController: _custom,
          error: _error ?? combined.error,
        ),
        if (_confirmingGitignore && _enablingGitignore)
          Container(
            padding: EdgeInsets.all(12 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10 * k,
              children: [
                Text(poolGitignoreEnableConfirm, style: TapText.sans(12.0714, height: 18.0, color: c.fg)),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  spacing: 8 * k,
                  children: [
                    TapButton(
                      label: '取消',
                      small: true,
                      onPressed: _saving ? null : () => setState(() => _confirmingGitignore = false),
                    ),
                    TapButton(
                      label: _saving ? '正在保存…' : '确认开启并保存',
                      primary: true,
                      small: true,
                      onPressed: _saving || combined.error != null ? null : () => _save(confirmed: true),
                    ),
                  ],
                ),
              ],
            ),
          )
        else ...[
          PoolNoticeBanner(
            tone: MetricTone.neutral,
            icon: TapIcon.info,
            body: _enablingGitignore ? poolGitignoreEnableConfirm : '新规则仅对之后的快照生效，不会撤回已经进入共享历史的文件。',
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapButton(label: '取消', onPressed: _saving ? null : () => closeLevel(context)),
              TapButton(
                label: _saving ? '正在保存…' : '保存排除规则',
                primary: true,
                onPressed: _saving || combined.error != null ? null : () => _save(),
              ),
            ],
          ),
        ],
      ],
    );
    return SplitLevels.of(context) == null ? SettingsScroll(child: content) : content;
  }
}

/// 在設定頁之外（如會話頁衝突保護橫條或專案授權面板）直接開啟本機寫回衝突處理面板。
Future<void> showPoolConflictSheet(
  BuildContext context, {
  required Api api,
  ServerSpace? space,
  required String shareId,
  required String shareName,
  required String txId,
  Map<String, PoolPeer> peersById = const {},
  ValueChanged<String>? onResolved,
}) {
  final mobile = UiScale.mobileOf(context);
  return showSheet<void>(
    context,
    title: '处理写回冲突',
    width: 600,
    height: mobile ? null : 720,
    builder: (_) => Padding(
      padding: EdgeInsets.all(mobile ? 0 : 18 * cssPx(context)),
      child: PoolConflictPage(
        api: api,
        space: space,
        shareId: shareId,
        shareName: shareName,
        txId: txId,
        peersById: peersById,
        onResolved: onResolved,
      ),
    ),
  );
}

/// 寫回衝突處理頁（`RECOVERY_REQUIRED`）。
class PoolConflictPage extends StatefulWidget {
  const PoolConflictPage({
    super.key,
    this.api,
    this.space,
    required this.shareId,
    required this.shareName,
    required this.txId,
    this.peersById = const {},
    this.onResolved,
  });

  /// 從設定頁外部（例如會話畫面直達本機處理衝突）開啟時直接傳入本機 `Api` 與 `ServerSpace`。
  final Api? api;
  final ServerSpace? space;
  final String shareId;
  final String shareName;
  final String txId;
  final Map<String, PoolPeer> peersById;
  final ValueChanged<String>? onResolved;

  @override
  State<PoolConflictPage> createState() => _PoolConflictPageState();
}

class _PoolConflictPageState extends State<PoolConflictPage> {
  PoolTransaction? _tx;
  var _loading = true;
  String? _error;

  String? _selectedAction; // retry | apply_b | keep_a | restore | each（逐個檔案選擇）
  /// 逐檔選擇：路徑 → 採用對方的版本（false 是保留本機）。
  final _picks = <String, bool>{};
  var _confirming = false;
  var _confirmingAbandon = false;
  var _submitting = false;
  String? _submitError;
  String? _notice;
  var _noticeTone = MetricTone.warning;
  PoolResolveResult? _resolved;
  PoolAbandonResult? _abandoned;
  var _clearingArtifacts = false;
  var _confirmClear = false;
  var _copiedIncoming = false;
  Timer? _copyTimer;
  final _confirmKey = GlobalKey();

  ServerSpace? _boundSpace;
  SettingsController? _controller;
  Api? _boundApi;

  /// 打開確認框並捲進畫面：框比按鈕高，手機上「確認」常在畫面外。
  void _askConfirm() {
    setState(() {
      _confirming = true;
      _confirmingAbandon = false;
      _submitError = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final box = _confirmKey.currentContext;
      if (!mounted || box == null) return;
      unawaited(
        Scrollable.ensureVisible(
          box,
          duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : TapMotion.normal,
          curve: TapMotion.ease,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ),
      );
    });
  }

  void _onPoolMessage(Map<String, dynamic> message) {
    final event = PoolEvent.fromMessage(message);
    if (event == null) return;
    if (event.refresh || event.shareId == widget.shareId) {
      unawaited(_load(silent: true));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = SettingsScope.maybeOf(context);
    final api = widget.api ?? controller?.scopedApi;
    if (api != null && _boundApi != api) {
      _controller = controller;
      _boundApi = api;
      _boundSpace?.unlisten(_onPoolMessage);
      _boundSpace = widget.space ?? controller?.spaceFor(controller.viewed);
      _boundSpace?.listen(_onPoolMessage);
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _boundSpace?.unlisten(_onPoolMessage);
    _copyTimer?.cancel();
    super.dispose();
  }

  PoolApi get _poolApi => PoolApi(_boundApi ?? widget.api ?? SettingsScope.of(context).scopedApi);

  bool get _writable => (_tx?.writable ?? false) && !(_controller?.viewingRelay ?? false);

  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final tx = await _poolApi.getTransaction(widget.shareId, widget.txId);
      if (!mounted) return;
      setState(() {
        // 看過之後又變了的檔要重新選擇。
        final before = {for (final item in _tx?.conflictItems ?? const <PoolTxItem>[]) item.path: item};
        final same = {
          for (final item in tx.conflictItems)
            if (item.selectable == true &&
                before[item.path]?.currentBytes == item.currentBytes &&
                before[item.path]?.currentModifiedAt == item.currentModifiedAt)
              item.path,
        };
        final picked = _picks.length;
        _picks.removeWhere((path, _) => !same.contains(path));
        if (_picks.length != picked) _confirming = false;
        _tx = tx;
        _loading = false;
        _error = null;
        if (tx.appliedItems.isEmpty && _selectedAction == 'restore') {
          _selectedAction = null;
          _confirming = false;
        }
        if (tx.unfinished != null && tx.unfinished!.isNotEmpty) {
          _selectedAction = null;
          _confirming = false;
        }
        if (tx.abandonSeen == null || tx.abandonSeen!.isEmpty) {
          _confirmingAbandon = false;
        }
      });
    } catch (error) {
      if (!mounted) return;
      if (!silent) {
        setState(() {
          _loading = false;
          _error = error.toString();
        });
      }
    }
  }

  void _handleActionApiError(ApiError error, {bool fromAbandon = false}) {
    final code = error.code ?? '';
    final msg = error.message.trim();
    if (code == 'conflict_changed') {
      setState(() {
        _submitting = false;
        _confirming = false;
        _confirmingAbandon = false;
        _selectedAction = null;
        _notice = msg.isNotEmpty ? msg : '冲突内容已变化，请重新查看';
        _noticeTone = MetricTone.warning;
      });
      unawaited(_load(silent: true));
      return;
    }
    if (code == 'resolution_unfinished') {
      setState(() {
        _submitting = false;
        _confirming = false;
        _selectedAction = null;
        _notice = msg.isNotEmpty ? msg : '上次选择的处理方式尚未完成，请继续写回';
        _noticeTone = MetricTone.warning;
      });
      unawaited(_load(silent: true));
      return;
    }
    if (code == 'waiting_branch' || code == 'source_in_branch' || code == 'unrecorded') {
      setState(() {
        _submitting = false;
        _confirming = false;
        if (fromAbandon || code == 'source_in_branch') _confirmingAbandon = false;
        _notice = msg.isNotEmpty ? msg : error.toString();
        _noticeTone = MetricTone.warning;
      });
      unawaited(_load(silent: true));
      return;
    }
    if (code == 'branch_unavailable' || code == 'folder_unreadable' || code == 'missing') {
      setState(() {
        _submitting = false;
        _confirming = false;
        _submitError = msg.isNotEmpty ? msg : error.toString();
      });
      unawaited(_load(silent: true));
      return;
    }
    setState(() {
      _submitting = false;
      _confirming = false;
      _submitError = msg.isNotEmpty ? msg : error.toString();
    });
    unawaited(_load(silent: true));
  }

  /// 停下後繼續寫回（或暫停中點擊「重试」）：送 `{action: "retry"}`，不帶 `seen`。
  Future<void> _continueWriteback() async {
    final tx = _tx;
    if (tx == null || _submitting || !_writable) return;
    setState(() {
      _submitting = true;
      _submitError = null;
      _notice = null;
    });
    try {
      final result = await _poolApi.resolveTransaction(widget.shareId, widget.txId, action: 'retry');
      final refreshed = await _poolApi.getTransaction(widget.shareId, widget.txId).catchError((_) => tx);
      if (!mounted) return;
      const banner = '写回已继续完成，共享文件夹已恢复同步';
      setState(() {
        _submitting = false;
        _confirming = false;
        _confirmingAbandon = false;
        _resolved = result;
        _tx = refreshed;
      });
      widget.onResolved?.call(banner);
    } on ApiError catch (error) {
      if (!mounted) return;
      _handleActionApiError(error);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = error.toString();
      });
    }
  }

  /// 放棄寫回：送 `POST …/abandon` 帶 `{"seen": abandonSeen}`。
  Future<void> _executeAbandon() async {
    final tx = _tx;
    final seen = tx?.abandonSeen?.trim() ?? '';
    if (tx == null || seen.isEmpty || _submitting || !_writable) return;
    setState(() {
      _submitting = true;
      _submitError = null;
      _notice = null;
    });
    try {
      final result = await _poolApi.abandonTransaction(widget.shareId, widget.txId, seen: seen);
      final refreshed = await _poolApi.getTransaction(widget.shareId, widget.txId).catchError((_) => tx);
      if (!mounted) return;
      const banner = '已放弃写回，共享文件夹已恢复同步';
      setState(() {
        _submitting = false;
        _confirmingAbandon = false;
        _abandoned = result;
        _tx = refreshed;
      });
      widget.onResolved?.call(banner);
    } on ApiError catch (error) {
      if (!mounted) return;
      _handleActionApiError(error, fromAbandon: true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _confirmingAbandon = false;
        _submitError = error.toString();
      });
    }
  }

  Future<void> _executeResolve() async {
    final tx = _tx;
    final action = _selectedAction;
    if (tx == null || action == null || _submitting) return;
    final seen = tx.seen;
    if (seen == null || seen.isEmpty) {
      setState(() => _submitError = '无法获取当前冲突版本，请刷新后重试');
      return;
    }
    setState(() {
      _submitting = true;
      _submitError = null;
      _notice = null;
    });
    final theirs = [
      if (action == 'each')
        for (final item in tx.conflictItems)
          if (_picks[item.path] == true) item.path,
    ];
    try {
      final result = await _poolApi.resolveTransaction(
        widget.shareId,
        widget.txId,
        // 全部採用對方時就是「采用对方的版本」，不必多一個提交。
        action: action != 'each' ? action : (theirs.length == tx.conflictItems.length ? 'apply_b' : 'keep_a'),
        seen: seen,
        theirs: theirs.length == tx.conflictItems.length ? const [] : theirs,
      );
      final refreshed = await _poolApi.getTransaction(widget.shareId, widget.txId).catchError((_) => tx);
      if (!mounted) return;
      final banner = action == 'restore' && result.skipped.isNotEmpty
          ? '冲突已处理，共享文件夹已恢复同步（${result.skipped.length} 个文件之后已被修改，未覆盖）'
          : '冲突已处理，共享文件夹已恢复同步';
      setState(() {
        _submitting = false;
        _confirming = false;
        _resolved = result;
        _tx = refreshed;
      });
      widget.onResolved?.call(banner);
    } on ApiError catch (error) {
      if (!mounted) return;
      _handleActionApiError(error);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _confirming = false;
        _submitError = error.toString();
      });
    }
  }

  Future<void> _clearArtifacts() async {
    if (_clearingArtifacts) return;
    setState(() {
      _clearingArtifacts = true;
      _submitError = null;
    });
    try {
      await _poolApi.clearArtifacts(widget.shareId, widget.txId);
      final refreshed = await _poolApi.getTransaction(widget.shareId, widget.txId);
      if (!mounted) return;
      setState(() {
        _clearingArtifacts = false;
        _confirmClear = false;
        _tx = refreshed;
        _notice = '已清除此笔事务的恢复文件';
        _noticeTone = MetricTone.success;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _clearingArtifacts = false;
        _submitError = error.toString();
      });
    }
  }

  void _copyIncomingPath(String text) {
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    _copyTimer?.cancel();
    setState(() => _copiedIncoming = true);
    _copyTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedIncoming = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final controller = SettingsScope.maybeOf(context);

    Widget wrap(Widget child) => SplitLevels.of(context) == null ? SettingsScroll(child: child) : child;

    if (_loading && _tx == null) {
      return wrap(
        Padding(
          padding: EdgeInsets.symmetric(vertical: 40 * k),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 10 * k,
            children: [
              Spinner(size: 16 * k, color: c.mutedFg),
              Text('正在读取冲突详情与备份清单…', style: settingsNoteStyle(c)),
            ],
          ),
        ),
      );
    }
    if (_error != null && _tx == null) {
      return wrap(
        PoolNoticeBanner(
          tone: MetricTone.destructive,
          icon: TapIcon.circleAlert,
          title: '无法读取冲突详情',
          body: _error!,
          trailing: TapButton(label: '重试', small: true, onPressed: _load),
        ),
      );
    }
    final tx = _tx;
    if (tx == null) return wrap(const SettingsEmpty('找不到写回记录。', inCard: false));

    final peerName = poolPeerName(tx.backendId, widget.peersById);
    final commit = shortCommit(tx.newCommit);
    final conflicts = tx.conflictItems;
    final applied = tx.appliedItems;
    final pending = tx.pendingItems;
    final remainingCount = conflicts.length + pending.length;
    final incomingRelPath = 'pool/shares/${widget.shareId}/recovery/${widget.txId}/incoming/';

    // 已放棄寫回（或剛送出放棄）
    if (tx.isAbandoned || _abandoned != null) {
      final abandonedMsg = (tx.message?.trim().isNotEmpty == true ? tx.message! : _abandoned?.message)?.trim();
      final leftovers = tx.leftovers ?? _abandoned?.leftovers;
      final abandonRetrySeen = tx.abandonSeen?.trim() ?? '';
      return wrap(
        SettingsSections(
          children: [
            PoolNoticeBanner(
              tone: MetricTone.neutral,
              icon: TapIcon.info,
              title: poolTxStateLabel('abandoned'),
              body: (abandonedMsg != null && abandonedMsg.isNotEmpty) ? abandonedMsg : '已放弃这次写回，提交仍保留在共享历史中。',
            ),
            if (!_writable)
              PoolNoticeBanner(
                tone: MetricTone.brand,
                icon: TapIcon.info,
                body: (controller?.viewingRelay ?? false) && controller?.viewedName != null
                    ? '正在通过中转查看「${controller!.viewedName}」的共享文件夹。处理写回记录请直接连接该执行内核。'
                    : '仅直接连接该执行内核时可操作写回记录，当前为只读查看。',
              ),
            if (abandonRetrySeen.isNotEmpty)
              PoolNoticeBanner(
                tone: MetricTone.warning,
                icon: TapIcon.triangleAlert,
                body: '放弃写回尚未完成，请再试一次。',
                trailing: _writable
                    ? TapButton(
                        label: _submitting ? '正在完成…' : '放弃写回',
                        primary: true,
                        small: true,
                        spin: _submitting,
                        onPressed: _submitting ? null : _executeAbandon,
                      )
                    : null,
              ),
            if (_notice != null) PoolNoticeBanner(tone: _noticeTone, icon: TapIcon.info, body: _notice!),
            if (_submitError != null) FormError(_submitError!),
            if (leftovers != null && leftovers.isNotEmpty)
              SettingsSection(
                title: '留在文件夹中的暂存文件（${leftovers.length} 项）',
                children: [
                  for (final item in leftovers)
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 8 * k),
                      child: Text(item.describe(), style: TapText.sans(12.0714, height: 18.0, color: c.fg)),
                    ),
                ],
              ),
            if ((tx.artifactsPath != null && tx.artifactsPath!.trim().isNotEmpty) || tx.artifacts)
              SettingsSection(
                title: '备份与恢复文件',
                children: [
                  if (tx.artifactsPath != null && tx.artifactsPath!.trim().isNotEmpty)
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 4 * k,
                        children: [
                          Text('备份位置', style: settingsNoteStyle(c)),
                          Text(tx.artifactsPath!.trim(), style: TapText.mono(11.6071, height: 17.5, color: c.fg2)),
                        ],
                      ),
                    ),
                  if (tx.artifacts)
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                      child: _confirmClear
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 10 * k,
                              children: [
                                Text(
                                  '立即清除此次保留的备份与暂存恢复文件？清除后无法再从恢复目录找回被取代的内容。',
                                  style: TapText.sans(12.0714, height: 18.0, color: c.fg),
                                ),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  spacing: 8 * k,
                                  children: [
                                    TapButton(
                                      label: '取消',
                                      small: true,
                                      onPressed: _clearingArtifacts
                                          ? null
                                          : () => setState(() => _confirmClear = false),
                                    ),
                                    ArmedDangerButton(
                                      label: _clearingArtifacts ? '正在清除…' : '清除备份',
                                      onPressed: _clearingArtifacts ? null : _clearArtifacts,
                                    ),
                                  ],
                                ),
                              ],
                            )
                          : Row(
                              spacing: 8 * k,
                              children: [
                                Expanded(
                                  child: Text(
                                    tx.artifactsExpireAt != null
                                        ? '备份保留至 ${formatPoolTime(tx.artifactsExpireAt!)}'
                                        : '备份默认保留 30 天',
                                    style: TapText.sans(12.0714, height: 18.0, color: c.fg2),
                                  ),
                                ),
                                if (_writable)
                                  TapButton(
                                    label: '清除备份',
                                    small: true,
                                    onPressed: _clearingArtifacts ? null : () => setState(() => _confirmClear = true),
                                  ),
                              ],
                            ),
                    ),
                ],
              ),
            Align(
              alignment: Alignment.centerLeft,
              child: TapButton(label: '返回目录详情', primary: true, onPressed: () => closeLevel(context)),
            ),
          ],
        ),
      );
    }

    // 已處理完成或已在其他設備處理完
    if (!tx.isRecoveryRequired || _resolved != null) {
      final skipped = _resolved?.skipped ?? tx.skipped;
      final theirs = _resolved?.theirs ?? tx.theirs;
      final resolution = _resolved?.resolution ?? tx.resolution;
      return wrap(
        SettingsSections(
          children: [
            PoolNoticeBanner(
              tone: MetricTone.success,
              icon: TapIcon.check,
              title: '该目录的写回冲突已处理完成，同步已恢复',
              body: resolution != null
                  ? '已采用处理方式：${theirs.isNotEmpty ? '逐个文件选择' : poolResolutionLabel(resolution, peerName: peerName)}。'
                  : '共享文件夹已解除封锁。',
            ),
            if (_notice != null) PoolNoticeBanner(tone: _noticeTone, icon: TapIcon.info, body: _notice!),
            if (_submitError != null) FormError(_submitError!),
            if (theirs.isNotEmpty)
              SettingsSection(
                title: '采用「$peerName」版本的文件（${theirs.length} 项）',
                children: [
                  for (final path in theirs)
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 8 * k),
                      child: Text(path, style: TapText.mono(12.0, height: 18.0, color: c.fg)),
                    ),
                ],
              ),
            if (skipped.isNotEmpty)
              SettingsSection(
                title: '未覆盖的本机文件（${skipped.length} 项）',
                children: [
                  for (final path in skipped)
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 8 * k),
                      child: Text(path, style: TapText.mono(12.0, height: 18.0, color: c.fg)),
                    ),
                ],
              ),
            if (tx.artifacts)
              SettingsSection(
                title: '恢复文件',
                children: [
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                    child: _confirmClear
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 10 * k,
                            children: [
                              Text(
                                '立即清除此次冲突处理保留的备份与暂存恢复文件？清除后无法再从恢复目录找回被取代的内容。',
                                style: TapText.sans(12.0714, height: 18.0, color: c.fg),
                              ),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.end,
                                spacing: 8 * k,
                                children: [
                                  TapButton(
                                    label: '取消',
                                    small: true,
                                    onPressed: _clearingArtifacts ? null : () => setState(() => _confirmClear = false),
                                  ),
                                  ArmedDangerButton(
                                    label: _clearingArtifacts ? '正在清除…' : '清除恢复文件',
                                    onPressed: _clearingArtifacts ? null : _clearArtifacts,
                                  ),
                                ],
                              ),
                            ],
                          )
                        : Row(
                            spacing: 8 * k,
                            children: [
                              Expanded(
                                child: Text(
                                  tx.artifactsExpireAt != null
                                      ? '备份与暂存文件保留至 ${formatPoolTime(tx.artifactsExpireAt!)}'
                                      : '备份与暂存文件默认保留 30 天',
                                  style: TapText.sans(12.0714, height: 18.0, color: c.fg2),
                                ),
                              ),
                              if (_writable)
                                TapButton(
                                  label: '提早清除恢复文件',
                                  small: true,
                                  onPressed: _clearingArtifacts ? null : () => setState(() => _confirmClear = true),
                                ),
                            ],
                          ),
                  ),
                ],
              ),
            Align(
              alignment: Alignment.centerLeft,
              child: TapButton(label: '返回目录详情', primary: true, onPressed: () => closeLevel(context)),
            ),
          ],
        ),
      );
    }

    final mode = poolRecoveryViewMode(tx);
    final txBranch = tx.displayBranch;
    final sourceBranch = (tx.source?.branch != null && tx.source!.branch!.trim().isNotEmpty)
        ? tx.source!.branch!.trim()
        : txBranch;
    final hasUnfinished = tx.unfinished != null && tx.unfinished!.trim().isNotEmpty;
    final showFourOptions =
        mode == PoolRecoveryViewMode.normalConflict ||
        mode == PoolRecoveryViewMode.conflictOrAbandon ||
        (mode == PoolRecoveryViewMode.canContinue && !hasUnfinished && tx.seen != null && tx.seen!.isNotEmpty);
    // 只有一個衝突時，下面的處理方式就是那一個檔的選擇。
    final perFile =
        showFourOptions && _writable && conflicts.length > 1 && conflicts.any((item) => item.selectable == true);
    final unpicked = [
      for (final item in conflicts)
        if (item.selectable == true && !_picks.containsKey(item.path)) item,
    ];
    final showConflictsSection = (tx.seen != null && tx.seen!.isNotEmpty) || conflicts.isNotEmpty;
    final progressNote = applied.isEmpty ? '整批核对时即已停止，本机目录尚未改动任何文件。' : '已写入前 ${applied.length} 项，随后停止；已写入文件均已保存独立备份。';
    final leftovers = tx.leftovers;
    final rawReason = tx.reason?.trim() ?? '';
    // 後端的原因常以「写回已暂停」開頭，標題已經寫過，說明裡不再重複。
    final pausedReason = rawReason.replaceFirst(RegExp('^写回已暂停[，。]'), '');

    final String topBannerTitle = switch (mode) {
      PoolRecoveryViewMode.canContinue => '写回已暂停 · 可以继续写回',
      PoolRecoveryViewMode.conflictOrAbandon => '写回已停止 · 等待选择处理方式',
      PoolRecoveryViewMode.missingFolderAbandon => '找不到共享的文件夹',
      PoolRecoveryViewMode.pausedAbandon => '写回已暂停',
      PoolRecoveryViewMode.blockedReasonOnly => '写回已停止 · 共享文件夹已封锁',
      PoolRecoveryViewMode.normalConflict => '写回已停止 · 共享文件夹已封锁',
    };
    final String topBannerBody = switch (mode) {
      PoolRecoveryViewMode.canContinue =>
        hasUnfinished
            ? '上次选择的“${poolResolutionLabel(tx.unfinished!, peerName: peerName)}”尚未完成，可以继续。'
            : '来源已切换回 $txBranch，可以继续写回。',
      PoolRecoveryViewMode.conflictOrAbandon => '这次推送没有记录分支，写回已停止。请查看文件后选择处理方式，选择后写入当前分支 $sourceBranch；也可以放弃写回。',
      PoolRecoveryViewMode.missingFolderAbandon => '找不到共享的文件夹，可能尚未挂载。重新挂载后可以继续写回；不再使用这个文件夹时，可以放弃写回。',
      PoolRecoveryViewMode.pausedAbandon =>
        pausedReason.isNotEmpty
            ? '${pausedReason.endsWith('。') ? pausedReason : '$pausedReason。'}不再需要这次写回时，可以放弃写回。'
            : '请切换回 $txBranch 后继续；如果这个分支已经删除或改名，可以放弃写回。',
      PoolRecoveryViewMode.blockedReasonOnly => rawReason,
      PoolRecoveryViewMode.normalConflict =>
        '写回来自「$peerName」${commit.isNotEmpty ? '（提交 $commit）' : ''}的改动时检测到本机文件已被外部修改。'
            '为避免改动被覆盖，已暂停全部同步（包括拉取与推送），处理完成前对方无法连接此文件夹。\n$progressNote',
    };

    // 主操作與確認框：逐個檔案選擇時緊接在檔案後面，選了整批的處理方式時接在那一段後面。
    final confirmArea = _confirming && _selectedAction != null
        ? _ResolveConfirmBox(
            key: _confirmKey,
            action: _selectedAction!,
            peerName: peerName,
            remainingCount: remainingCount,
            conflictCount: conflicts.length,
            theirsCount: conflicts.where((item) => _picks[item.path] == true).length,
            pendingCount: pending.length,
            appliedCount: applied.length,
            submitting: _submitting,
            onCancel: () => setState(() => _confirming = false),
            onConfirm: _executeResolve,
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6 * k,
            children: [
              TapButton(
                label: _submitting ? '正在处理…' : '确认处理并恢复同步',
                primary: true,
                block: true,
                onPressed: _selectedAction == null || _submitting || (_selectedAction == 'each' && unpicked.isNotEmpty)
                    ? null
                    : _askConfirm,
              ),
              if (_selectedAction == null) Text('请选择一种处理方式。', style: settingsNoteStyle(c)),
              if (_selectedAction == 'each' && unpicked.isNotEmpty)
                Text('还有 ${unpicked.length} 个冲突文件未选择版本。', style: settingsNoteStyle(c)),
            ],
          );

    return wrap(
      SettingsSections(
        children: [
          PoolNoticeBanner(
            tone: mode == PoolRecoveryViewMode.canContinue ? MetricTone.brand : MetricTone.warning,
            icon: mode == PoolRecoveryViewMode.canContinue ? TapIcon.refreshCw : TapIcon.triangleAlert,
            title: topBannerTitle,
            body: topBannerBody,
            trailing: mode == PoolRecoveryViewMode.blockedReasonOnly
                ? TapButton(label: '刷新', small: true, onPressed: _loading ? null : _load)
                : null,
          ),
          if (!_writable)
            PoolNoticeBanner(
              tone: MetricTone.brand,
              icon: TapIcon.info,
              body: (controller?.viewingRelay ?? false) && controller?.viewedName != null
                  ? '正在通过中转查看「${controller!.viewedName}」的共享文件夹。处理写回冲突请直接连接该执行内核。'
                  : '仅直接连接该执行内核时可处理写回冲突，当前为只读查看。',
            ),
          if (mode == PoolRecoveryViewMode.normalConflict &&
              tx.reason != null &&
              poolConflictReasonLabel(tx.reason!).isNotEmpty &&
              (conflicts.isEmpty || poolConflictReasonLabel(tx.reason!, includePath: false) != '本机文件已被修改'))
            PoolNoticeBanner(
              tone: MetricTone.destructive,
              icon: TapIcon.circleAlert,
              body: poolConflictReasonLabel(tx.reason!),
            ),
          if (_notice != null) PoolNoticeBanner(tone: _noticeTone, icon: TapIcon.triangleAlert, body: _notice!),
          if (_submitting) PoolNoticeBanner(tone: MetricTone.brand, icon: TapIcon.refreshCw, body: '正在应用处理并校验本机目录…'),
          if (_submitError != null) FormError(_submitError!),

          // 停下的寫回：可繼續或可放棄的操作區（唯讀時不給按鈕）
          if (_writable &&
              (mode == PoolRecoveryViewMode.canContinue ||
                  mode == PoolRecoveryViewMode.conflictOrAbandon ||
                  mode == PoolRecoveryViewMode.missingFolderAbandon ||
                  mode == PoolRecoveryViewMode.pausedAbandon))
            _confirmingAbandon && tx.abandonSeen != null && tx.abandonSeen!.isNotEmpty
                ? _AbandonConfirmBox(
                    branch: txBranch,
                    leftovers: leftovers,
                    submitting: _submitting,
                    onCancel: () => setState(() => _confirmingAbandon = false),
                    onConfirm: _executeAbandon,
                  )
                : Wrap(
                    spacing: 8 * k,
                    runSpacing: 8 * k,
                    children: [
                      if (mode == PoolRecoveryViewMode.canContinue)
                        TapButton(
                          label: _submitting ? '正在继续写回…' : '继续写回',
                          primary: true,
                          spin: _submitting,
                          onPressed: _submitting ? null : _continueWriteback,
                        ),
                      if (mode == PoolRecoveryViewMode.pausedAbandon)
                        TapButton(
                          label: _submitting ? '正在重试…' : '重试',
                          primary: true,
                          spin: _submitting,
                          onPressed: _submitting ? null : _continueWriteback,
                        ),
                      if ((mode == PoolRecoveryViewMode.conflictOrAbandon ||
                              mode == PoolRecoveryViewMode.missingFolderAbandon ||
                              mode == PoolRecoveryViewMode.pausedAbandon) &&
                          tx.abandonSeen != null &&
                          tx.abandonSeen!.isNotEmpty)
                        TapButton(
                          label: '放弃写回',
                          danger: true,
                          onPressed: _submitting
                              ? null
                              : () => setState(() {
                                  _confirmingAbandon = true;
                                  _confirming = false;
                                  _submitError = null;
                                }),
                        ),
                    ],
                  ),

          // 分區 1：衝突文件（僅有 seen 或有衝突項目時顯示，避免 seen==null 時誤寫「未检测到冲突文件」）
          if (showConflictsSection)
            SettingsSection(
              title: '冲突文件（${conflicts.length} 项）',
              children: [
                if (conflicts.isEmpty)
                  const SettingsEmptyState('未检测到冲突文件', hint: '可尝试重试写回。', icon: TapIcon.circleCheck)
                else
                  for (final item in conflicts)
                    _ConflictItemRow(
                      key: ValueKey('${item.path}@${tx.seen}'),
                      item: item,
                      peerName: peerName,
                      load: _writable && item.selectable != null
                          ? () => _poolApi.conflictDiff(widget.shareId, widget.txId, item.path)
                          : null,
                      theirs: _picks[item.path],
                      onPick: !perFile
                          ? null
                          : (theirs) {
                              if (_submitting) return;
                              setState(() {
                                _picks[item.path] = theirs;
                                _selectedAction = 'each';
                                _confirming = false;
                              });
                            },
                    ),
              ],
            ),

          if (perFile && _selectedAction == 'each') confirmArea,

          // 分區 2：處理方式（整批四選一；有 unfinished 或等待切換／找不到資料夾／原因阻擋時不顯示）
          if (showFourOptions) ...[
            SettingsSection(
              title: perFile ? '处理方式（逐个选择，或整批处理）' : '处理方式（四选一，套用到剩余全部项目）',
              children: [
                if (perFile)
                  _ResolveOptionCard(
                    title: '逐个文件选择',
                    note: '按上方每个冲突文件的选择处理，其余无冲突的改动照常写回，随后生成快照。本机被取代的内容先移到恢复目录，保留 30 天。',
                    selected: _selectedAction == 'each',
                    enabled: !_submitting,
                    onSelect: () => setState(() {
                      _selectedAction = 'each';
                      _confirming = false;
                    }),
                  ),
                _ResolveOptionCard(
                  title: '重试写回',
                  note: '已在本机把冲突文件改回原样，或已关闭占用文件的程序时使用。重新核对剩余的全部项目，一致才写回。',
                  selected: _selectedAction == 'retry',
                  enabled: _writable && !_submitting,
                  onSelect: () => setState(() {
                    _selectedAction = 'retry';
                    _confirming = false;
                  }),
                ),
                _ResolveOptionCard(
                  title: '采用「$peerName」的版本',
                  note: '剩余的全部项目写入「$peerName」推送的内容。本机当前内容先移到恢复目录，保留 30 天。',
                  selected: _selectedAction == 'apply_b',
                  enabled: _writable && !_submitting,
                  onSelect: () => setState(() {
                    _selectedAction = 'apply_b';
                    _confirming = false;
                  }),
                ),
                _ResolveOptionCard(
                  title: '保留本机的版本',
                  note: '冲突文件保留本机当前内容，其余无冲突的改动照常写回，随后生成快照；「$peerName」下次拉取会看到本机的版本。',
                  selected: _selectedAction == 'keep_a',
                  enabled: _writable && !_submitting,
                  onSelect: () => setState(() {
                    _selectedAction = 'keep_a';
                    _confirming = false;
                  }),
                  extra: Padding(
                    padding: EdgeInsets.only(top: 6 * k),
                    child: PoolFold(
                      title: '要先手动合并？',
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 6 * k,
                        children: [
                          Text('推送内容暂存在执行内核数据目录的以下相对位置，把需要的改动合并到本机文件后，选择此项：', style: settingsNoteStyle(c)),
                          Row(
                            spacing: 8 * k,
                            children: [
                              Expanded(
                                child: Text(
                                  '<数据目录>/$incomingRelPath',
                                  style: TapText.mono(11.1429, height: 16.5, color: c.fg2),
                                ),
                              ),
                              TapButton(
                                label: _copiedIncoming ? '已复制' : '复制路径',
                                small: true,
                                onPressed: () => _copyIncomingPath(incomingRelPath),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                _ResolveOptionCard(
                  title: '撤销这次推送',
                  note: applied.isEmpty
                      ? '本机目录尚未改动，无需撤销。'
                      : '从独立备份逆序还原本次已写入的 ${applied.length} 个文件，随后生成快照撤销「$peerName」的这次改动。之后又在本机修改过的文件不会被覆盖，会单独列出。',
                  selected: _selectedAction == 'restore',
                  enabled: _writable && !_submitting && applied.isNotEmpty,
                  disabledReason: applied.isEmpty ? '本机目录尚未改动，无需撤销' : null,
                  onSelect: () => setState(() {
                    _selectedAction = 'restore';
                    _confirming = false;
                  }),
                ),
              ],
            ),

            if (_writable && !(perFile && _selectedAction == 'each')) confirmArea,
          ],

          // 留在共享資料夾裡的暫存檔（leftovers == null 表示讀不到資料夾，絕不寫成「没有」）
          if (leftovers != null && leftovers.isNotEmpty)
            SettingsSection(
              title: '留在文件夹中的暂存文件（${leftovers.length} 项）',
              children: [
                for (final item in leftovers)
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 8 * k),
                    child: Text(item.describe(), style: TapText.sans(12.0714, height: 18.0, color: c.fg)),
                  ),
              ],
            ),

          // 分區 3：本次已寫入的文件（僅 M > 0 時顯示，預設折疊）
          if (applied.isNotEmpty)
            SettingsSection(
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
                  child: PoolFold(
                    title: '本次已写入的文件（${applied.length} 项 · 已保存独立备份）',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 6 * k,
                      children: [for (final item in applied) _CompactItemRow(item: item)],
                    ),
                  ),
                ),
              ],
            ),

          // 分區 4：尚未寫入的其餘改動（預設折疊）
          if (pending.isNotEmpty)
            SettingsSection(
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
                  child: PoolFold(
                    title: '尚未写入的其余改动（${pending.length} 项）',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 6 * k,
                      children: [for (final item in pending) _CompactItemRow(item: item)],
                    ),
                  ),
                ),
              ],
            ),

          if (tx.artifactsPath != null && tx.artifactsPath!.trim().isNotEmpty)
            SettingsSection(
              title: '备份位置',
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
                  child: Text(tx.artifactsPath!.trim(), style: TapText.mono(11.6071, height: 17.5, color: c.fg2)),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _AbandonConfirmBox extends StatelessWidget {
  const _AbandonConfirmBox({
    required this.branch,
    required this.leftovers,
    required this.submitting,
    required this.onCancel,
    required this.onConfirm,
  });

  final String branch;
  final List<PoolTxLeftover>? leftovers;
  final bool submitting;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: mix(c.destructive, 0.05, c.bg),
        border: Border.all(color: mix(c.destructive, 0.35, c.border), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Text(
            '放弃后，共享会恢复同步，文件夹里的文件保持现状：已写入的不会还原，未写入的不会补上。提交仍保留在 $branch 的共享历史中，备份保留 30 天。',
            style: TapText.sans(12.5357, height: 19.5, color: c.fg),
          ),
          if (leftovers != null && leftovers!.isNotEmpty) ...[
            Text(
              '以下暂存文件留在共享文件夹中，放弃后不会自动删除或改名：',
              style: TapText.sans(11.6071, height: 17.5, weight: FontWeight.w500, color: c.fg),
            ),
            for (final item in leftovers!)
              Text(item.describe(), style: TapText.sans(11.6071, height: 17.5, color: c.fg2)),
          ],
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapButton(label: '取消', onPressed: submitting ? null : onCancel),
              ArmedDangerButton(label: submitting ? '正在放弃…' : '放弃写回', onPressed: submitting ? null : onConfirm),
            ],
          ),
        ],
      ),
    );
  }
}

class _ConflictItemRow extends StatefulWidget {
  const _ConflictItemRow({super.key, required this.item, required this.peerName, this.load, this.theirs, this.onPick});

  final PoolTxItem item;
  final String peerName;

  /// 讀取內容對照；null 時（唯讀、舊版執行內核）不提供。
  final Future<PoolFileDiff> Function()? load;

  /// 這個檔的選擇：true 採用對方、false 保留本機、null 尚未選擇。
  final bool? theirs;
  final ValueChanged<bool>? onPick;

  @override
  State<_ConflictItemRow> createState() => _ConflictItemRowState();
}

class _ConflictItemRowState extends State<_ConflictItemRow> {
  var _open = false;
  late final _diff = PoolDiffLoader(() => widget.load!());

  @override
  void dispose() {
    _diff.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final details = <String>[
      if (item.before != null) '推送前 ${formatPoolBytes(item.before!.bytes)}',
      if (item.after != null) '推送后 ${formatPoolBytes(item.after!.bytes)}',
      if (item.currentBytes != null) '本机当前 ${formatPoolBytes(item.currentBytes!)}',
      if (item.currentModifiedAt != null) '本机修改于 ${formatPoolTime(item.currentModifiedAt!)}',
    ];
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4 * k,
        children: [
          Wrap(
            spacing: 6 * k,
            runSpacing: 4 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(item.path, style: TapText.mono(12.0714, height: 18.0, color: c.fg)),
              MetricPill(text: item.changeLabel, tone: MetricTone.neutral, compact: true),
              if (item.reason != null && poolConflictReasonLabel(item.reason!, includePath: false).isNotEmpty)
                MetricPill(
                  text: poolConflictReasonLabel(item.reason!, includePath: false),
                  tone: MetricTone.warning,
                  compact: true,
                ),
            ],
          ),
          if (details.isNotEmpty)
            Text(details.join(' · '), style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
          if (widget.load != null)
            Disclosure(
              summary: '查看差异',
              open: _open,
              onToggle: () {
                setState(() => _open = !_open);
                if (_open) unawaited(_diff.load());
              },
              child: PoolDiffBody(
                loader: _diff,
                legend: '− 本机当前内容，＋ 「${widget.peerName}」推送的内容',
                same: '两边内容相同，仅权限不同或已手动改为一致。',
              ),
            ),
          if (widget.onPick case final onPick?)
            item.selectable == true
                ? Padding(
                    padding: EdgeInsets.only(top: 6 * k),
                    child: Segmented<bool>(
                      label: '${item.path} 采用哪一方的版本',
                      items: const [
                        SegmentItem(value: false, title: '保留本机'),
                        SegmentItem(value: true, title: '采用对方'),
                      ],
                      value: widget.theirs,
                      onSelect: onPick,
                    ),
                  )
                : Text('此文件无法单独选择，逐个文件选择时保留本机内容。', style: settingsNoteStyle(c)),
        ],
      ),
    );
  }
}

class _CompactItemRow extends StatelessWidget {
  const _CompactItemRow({required this.item});

  final PoolTxItem item;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Row(
      spacing: 8 * k,
      children: [
        MetricPill(text: item.changeLabel, tone: MetricTone.neutral, compact: true),
        Expanded(
          child: Text(
            item.path,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TapText.mono(11.6071, height: 17.0, color: c.fg2),
          ),
        ),
      ],
    );
  }
}

class _ResolveOptionCard extends StatelessWidget {
  const _ResolveOptionCard({
    required this.title,
    required this.note,
    required this.selected,
    required this.enabled,
    required this.onSelect,
    this.disabledReason,
    this.extra,
  });

  final String title;
  final String note;
  final bool selected;
  final bool enabled;
  final VoidCallback onSelect;
  final String? disabledReason;
  final Widget? extra;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final semantics =
        '处理方式：$title，${selected ? '已选中' : '未选中'}${!enabled && disabledReason != null ? '，不可用，$disabledReason' : ''}';
    return FocusTap(
      onTap: enabled ? onSelect : null,
      radius: 0,
      unit: k,
      child: Semantics(
        inMutuallyExclusiveGroup: true,
        selected: selected,
        enabled: enabled,
        label: semantics,
        onTap: enabled ? onSelect : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? onSelect : null,
          child: Opacity(
            opacity: enabled ? 1.0 : 0.55,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: 56 * k),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 10 * k,
                  children: [
                    Padding(
                      padding: EdgeInsets.only(top: 2 * k),
                      child: RadioDot(on: selected),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 4 * k,
                        children: [
                          Text(
                            title,
                            style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                          ),
                          Text(note, style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg)),
                          ?extra,
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ResolveConfirmBox extends StatelessWidget {
  const _ResolveConfirmBox({
    super.key,
    required this.action,
    required this.peerName,
    required this.remainingCount,
    required this.conflictCount,
    this.theirsCount = 0,
    required this.pendingCount,
    required this.appliedCount,
    required this.submitting,
    required this.onCancel,
    required this.onConfirm,
  });

  final String action;
  final String peerName;
  final int remainingCount;
  final int conflictCount;

  /// 逐檔選擇時採用對方版本的檔數。
  final int theirsCount;
  final int pendingCount;
  final int appliedCount;
  final bool submitting;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final dangerous = action == 'apply_b' || action == 'restore' || (action == 'each' && theirsCount > 0);
    final confirm = '确认${action == 'each' ? '按选择处理' : poolResolutionLabel(action, peerName: peerName)}';
    final summary = switch (action) {
      'retry' => '将重新核对剩余的 $remainingCount 项改动，一致时写回本机目录并解除封锁。',
      'apply_b' => '将用「$peerName」推送的内容覆盖本机的 $remainingCount 个文件；被覆盖的本机内容保留在恢复目录 30 天。',
      'keep_a' => '冲突的 $conflictCount 个文件保留本机内容，其余 $pendingCount 项改动写回本机目录，随后生成快照并解除封锁。',
      'each' => [
        '冲突的 $conflictCount 个文件中',
        if (theirsCount > 0) '，$theirsCount 个采用「$peerName」的版本',
        if (theirsCount < conflictCount) '，${conflictCount - theirsCount} 个保留本机内容',
        if (pendingCount > 0) '；其余 $pendingCount 项改动写回本机目录',
        theirsCount > 0 ? '。被取代的本机内容保留在恢复目录 30 天。' : '。',
      ].join(),
      'restore' => '将从独立备份还原本次已写入的 $appliedCount 个文件，随后生成快照并解除封锁。',
      _ => '',
    };
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: dangerous ? mix(c.destructive, 0.05, c.bg) : mix(c.brand, 0.06, c.bg),
        border: Border.all(
          color: dangerous ? mix(c.destructive, 0.35, c.border) : mix(c.brand, 0.35, c.border),
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Text(summary, style: TapText.sans(12.5357, height: 19.5, color: c.fg)),
          Text('本机原有的 Git 提交历史不受影响；影子仓库的提交只会向前，不会回退。', style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg)),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapButton(label: '取消', onPressed: submitting ? null : onCancel),
              if (dangerous)
                ArmedDangerButton(label: submitting ? '正在处理…' : confirm, onPressed: submitting ? null : onConfirm)
              else
                TapButton(
                  label: submitting ? '正在处理…' : confirm,
                  primary: true,
                  onPressed: submitting ? null : onConfirm,
                ),
            ],
          ),
        ],
      ),
    );
  }
}
