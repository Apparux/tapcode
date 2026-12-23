// B 端共享副本同步詳情頁。
// 電腦端位於設定右側分欄次級頁，手機端自右側推入整頁；
// 涵蓋同步概覽（含本地狀態：未提交的改動、領先與落後）、恢復關聯確認條（needsConfirmation）、一鍵更新到最新（update）、
// 一鍵推送本地改動（push）、檢查並拉取最新改動（fetch）、重新查詢寫回結果（GET /pushes?recheck=1，絕不重推）、
// 推送紀錄與移除條目（保留本地檔案）。一鍵更新與推送只在新後端（副本帶 `local`、`sourceChanged`）出現。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../api/models.dart' show Session;
import '../../logic/agent_kinds.dart' show agentNameOf;
import '../../logic/format.dart' show relativeTime;
import '../../logic/pool.dart';
import '../../logic/title.dart' show displayTitle;
import '../../logic/worktree.dart' show sessionWorkPath;
import '../../ui/key_focus.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import '../../ui/ui_scale.dart';
import 'parts.dart';
import 'pool_parts.dart';
import 'pool_push_sheet.dart' show showPoolPushSheet;
import 'settings.dart';

class PoolReplicaDetailPage extends StatefulWidget {
  const PoolReplicaDetailPage({
    super.key,
    required this.replicaId,
    required this.initialReplica,
    this.initialServer,
    this.initialWritable = true,
    this.onChanged,
  });

  final String replicaId;
  final PoolReplica initialReplica;
  final PoolSourceServer? initialServer;
  final bool initialWritable;
  final VoidCallback? onChanged;

  @override
  State<PoolReplicaDetailPage> createState() => _PoolReplicaDetailPageState();
}

class _PoolReplicaDetailPageState extends State<PoolReplicaDetailPage> {
  late PoolReplica _replica = widget.initialReplica;
  PoolSourceServer? _server;
  late bool _writable = widget.initialWritable;

  List<PoolPush> _pushes = const [];
  var _loading = true;
  String? _loadError;
  String? _pushesError;

  var _cloning = false;
  var _fetching = false;
  var _confirmingLink = false;
  var _rechecking = false;
  var _removing = false;
  var _askingRemove = false;
  var _updating = false;
  var _pushing = false;
  var _switching = false;

  /// 推送前確認開著（不算推送中，只擋住再按一次）。
  var _confirmingPush = false;
  var _copied = false;
  Timer? _copiedTimer;

  /// 推送前提交未提交改動的說明（可留空，留空時後端用預設說明）。
  final _pushMessage = TextEditingController();

  /// 最近一次「更新到最新」或「推送本地改动」的結果（畫在「同步操作」上方，帶下一步）。
  PoolActionOutcome? _outcome;

  /// 結果是「已更新到最新」「已是最新」「已推送并写回」且當時來源沒有新版本：之後重讀到來源又有新版本就收起，免得跟
  /// 「有新版本」或分叉的說明並排，看起來像現在的狀態。寫回衝突、待確認與失敗的結果仍待處理，照舊留到下一次操作。
  var _outcomeUntilUpdate = false;

  String? _notice;
  MetricTone _noticeTone = MetricTone.success;
  String? _actionError;
  PoolArchivePrompt? _archivePrompt;
  var _archivePromptUpdated = false;
  String? _archiveError;

  ServerSpace? _space;
  var _subscribed = false;
  var _gen = 0;

  @override
  void initState() {
    super.initState();
    _server = widget.initialServer;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = SettingsScope.of(context);
    final nextSpace = controller.spaceFor(controller.viewed);
    if (_space != nextSpace) {
      _unsubscribe();
      _space = nextSpace;
      _subscribe();
      unawaited(_load());
    } else if (!_subscribed) {
      _subscribe();
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _pushMessage.dispose();
    _unsubscribe();
    super.dispose();
  }

  void _subscribe() {
    if (_subscribed || _space == null) return;
    _space!.listen(_onSpaceMessage);
    _subscribed = true;
  }

  void _unsubscribe() {
    if (!_subscribed || _space == null) return;
    _space!.unlisten(_onSpaceMessage);
    _subscribed = false;
  }

  void _onSpaceMessage(Map<String, dynamic> msg) {
    final event = PoolEvent.fromMessage(msg);
    if (event == null) return;
    if (event.refresh || event.replicaId == widget.replicaId) {
      unawaited(_load(silent: true));
    }
  }

  PoolApi _poolApi() => PoolApi(SettingsScope.of(context).scopedApi);

  bool get _anyBusy =>
      _cloning || _fetching || _confirmingLink || _rechecking || _removing || _updating || _pushing || _switching;

  String get _serverName => _replica.serverName.isNotEmpty ? _replica.serverName : (_server?.name ?? '来源执行内核');

  Future<void> _load({bool silent = false}) async {
    final gen = ++_gen;
    final controller = SettingsScope.of(context);
    final api = _poolApi();
    if (!silent) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final results = await Future.wait<Object?>([
        api.listReplicas(),
        api.listReplicaPushes(widget.replicaId).then<Object?>((v) => v, onError: (Object e) => e),
      ]);
      if (!mounted || gen != _gen) return;
      final list = results[0] as PoolReplicasList;
      PoolReplica? found;
      for (final item in list.replicas) {
        if (item.id == widget.replicaId) {
          found = item;
          break;
        }
      }
      PoolSourceServer? server;
      final serverId = found?.serverId ?? _replica.serverId;
      for (final item in list.servers) {
        if (item.id == serverId) {
          server = item;
          break;
        }
      }
      final pushesResult = results[1];
      setState(() {
        if (found != null) {
          final branchStateChanged =
              _replica.isSourcePaused != found.isSourcePaused ||
              _replica.sourceState != found.sourceState ||
              _replica.isUnrelated != found.isUnrelated ||
              poolSourceBranchSwitched(_replica) != poolSourceBranchSwitched(found);
          _replica = found;
          if (branchStateChanged) {
            _outcome = null;
            _outcomeUntilUpdate = false;
            _notice = null;
            _actionError = null;
          } else if (_outcomeUntilUpdate && found.hasUpdate) {
            _outcome = null;
            _outcomeUntilUpdate = false;
          }
        }
        _server = server ?? _server;
        _writable = list.writable && !controller.viewingRelay;
        if (pushesResult is List<PoolPush>) {
          _pushes = pushesResult;
          _pushesError = null;
        } else if (pushesResult != null) {
          _pushesError = pushesResult is ApiError ? pushesResult.message : '$pushesResult';
        }
        _loading = false;
        _loadError = null;
      });
    } catch (err) {
      if (!mounted || gen != _gen) return;
      setState(() {
        _loading = false;
        _loadError = err is ApiError ? err.message : '$err';
      });
    }
  }

  Future<void> _copyPath() async {
    await Clipboard.setData(ClipboardData(text: _replica.path));
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _cloneReplica({PoolArchiveConfirm? archiveConfirm}) async {
    if (_anyBusy || !_writable) return;
    setState(() {
      _cloning = true;
      _actionError = null;
      _archiveError = null;
      _notice = null;
    });
    try {
      final result = await _poolApi().cloneReplica(_replica.id, archiveConfirm: archiveConfirm);
      if (!mounted) return;
      setState(() {
        _replica = result.replica;
        _cloning = false;
        _archivePrompt = null;
        _archivePromptUpdated = false;
        _archiveError = null;
        _noticeTone = MetricTone.success;
        _notice = result.archived?.noticeText() ?? '已取得本地副本。';
      });
      widget.onChanged?.call();
      unawaited(_load(silent: true));
    } catch (err) {
      if (!mounted) return;
      final prompt = PoolArchivePrompt.fromApiError(err);
      setState(() {
        _cloning = false;
        if (prompt != null) {
          _archivePrompt = prompt;
          _archivePromptUpdated = archiveConfirm != null;
          _archiveError = null;
          _actionError = null;
        } else if (_archivePrompt != null && err is ApiError && err.code == 'directory_in_use') {
          _archiveError = err.message;
          _actionError = null;
        } else if (_archivePrompt != null && archiveConfirm != null) {
          _archiveError = err is ApiError ? err.message : '$err';
          _actionError = null;
        } else {
          _actionError = err is ApiError ? err.message : '$err';
        }
      });
    }
  }

  Future<void> _fetchReplica({required bool confirm}) async {
    if (_anyBusy || !_writable) return;
    setState(() {
      if (confirm) {
        _confirmingLink = true;
      } else {
        _fetching = true;
      }
      _actionError = null;
      _notice = null;
    });
    try {
      final updated = await _poolApi().fetchReplica(_replica.id, confirm: confirm);
      if (!mounted) return;
      setState(() {
        _replica = updated;
        _fetching = false;
        _confirmingLink = false;
        _noticeTone = MetricTone.success;
        // 新後端能一鍵快進時指向「更新到最新」；與來源分叉時寫要在會話中合併；無共同歷史時引導切換分支；舊後端才引導拉取。
        final branch = updated.displayBranch;
        final unrelated = updated.isUnrelated;
        final diverged = poolDiverged(updated);
        final quick = updated.quickSync && !diverged && !unrelated;
        if (confirm) {
          _notice = unrelated
              ? '已恢复同步关联。${poolUnrelatedText(updated.effectiveSourceBranch)}'
              : !updated.hasUpdate
              ? '已恢复同步关联，当前已是最新快照。'
              : quick
              ? '已恢复同步关联，来源有新版本，可点击「更新到最新」快进本地副本。'
              : diverged
              ? '已恢复同步关联，来源有新版本。$poolDivergedText'
              : '已恢复同步关联，来源有新版本（origin/$branch 已更新），请在会话或右侧栏「Git」中合并。';
        } else {
          _notice = unrelated
              ? '已获取来源最新提交（origin/$branch 已更新）。${poolUnrelatedText(updated.effectiveSourceBranch)}'
              : !updated.hasUpdate
              ? '已同步至最新快照，来源暂无新改动。'
              : quick
              ? '已获取来源最新提交（origin/$branch 已更新），可点击「更新到最新」快进本地副本。'
              : diverged
              ? '已获取来源最新提交（origin/$branch 已更新）。$poolDivergedText'
              : '已获取来源最新提交（origin/$branch 已更新），请在会话或右侧栏「Git」中拉取或合并，本地未提交改动未被覆盖。';
        }
      });
      widget.onChanged?.call();
      unawaited(_load(silent: true));
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _fetching = false;
        _confirmingLink = false;
        _actionError = err is ApiError ? err.message : '$err';
      });
    }
  }

  /// 一鍵更新到最新（`POST /update`）：成功寫改了幾個檔或已是最新；409 照後端的說明寫並給下一步。
  Future<void> _updateReplica() async {
    if (_anyBusy || !_writable) return;
    setState(() {
      _updating = true;
      _outcome = null;
      _notice = null;
      _actionError = null;
    });
    try {
      final result = await _poolApi().updateReplica(_replica.id);
      if (!mounted) return;
      setState(() {
        if (result.replica case final replica?) _replica = replica;
        _updating = false;
        _outcome = poolUpdateOutcome(result);
        _outcomeUntilUpdate = !_replica.hasUpdate;
      });
      widget.onChanged?.call();
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _updating = false;
        _outcome = poolUpdateErrorOutcome(err);
        _outcomeUntilUpdate = false;
      });
    }
    // 失敗時本地狀態也可能已變（例如已取得新提交）：一併重讀。
    unawaited(_load(silent: true));
  }

  /// 切換副本到來源分支（`POST /switch`）：無共同歷史或來源已切換分支時呼叫；失敗原位顯示後端 `error`。
  Future<void> _switchReplicaBranch(String target) async {
    if (_anyBusy || !_writable) return;
    setState(() {
      _switching = true;
      _outcome = null;
      _notice = null;
      _actionError = null;
    });
    try {
      final result = await _poolApi().switchReplica(_replica.id, branch: target);
      if (!mounted) return;
      setState(() {
        if (result.replica case final replica?) _replica = replica;
        _switching = false;
        _outcome = poolSwitchOutcome(result, branch: target);
        _outcomeUntilUpdate = !_replica.hasUpdate;
      });
      widget.onChanged?.call();
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _switching = false;
        _actionError = err is ApiError ? err.message : '$err';
      });
    }
    unawaited(_load(silent: true));
  }

  /// 一鍵推送本地改動（`POST /push`）：先列出會提交的檔請使用者確認（舊版執行內核沒有這一步，照舊直接推送），有未提交改動
  /// 時先全部提交再推送；推送時帶回確認時的指紋，改動在確認後變了就不推送。寫回衝突或被拒絕也是 200，照 `push.state` 寫。
  Future<void> _pushReplica() async {
    if (_anyBusy || _confirmingPush || !_writable) return;
    setState(() {
      _pushing = true;
      _outcome = null;
      _notice = null;
      _actionError = null;
    });
    try {
      final preview = await _poolApi().remoteReplicaPushPreview(_replica.id);
      if (!mounted) return;
      if (preview != null) {
        // 確認畫面開著時還沒開始推送：按鈕先恢復原樣，確認後才寫「正在推送…」。
        setState(() {
          _pushing = false;
          _confirmingPush = true;
        });
        final confirmed = await showPoolPushSheet(context, preview: preview, target: _serverName);
        _confirmingPush = false;
        if (!mounted || !confirmed) return;
        setState(() => _pushing = true);
      }
      final result = await _poolApi().pushReplica(
        _replica.id,
        message: _pushMessage.text,
        expect: preview?.fingerprint,
      );
      if (!mounted) return;
      setState(() {
        if (result.replica case final replica?) _replica = replica;
        if (result.push case final push?) _pushes = [push, ..._pushes.where((p) => p.stream != push.stream)];
        _pushing = false;
        _outcome = poolPushOutcome(result, serverName: _serverName);
        _outcomeUntilUpdate = _outcome!.ok && !_replica.hasUpdate;
        _pushMessage.clear();
      });
      widget.onChanged?.call();
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _pushing = false;
        _outcome = poolPushErrorOutcome(err);
        _outcomeUntilUpdate = false;
      });
    }
    unawaited(_load(silent: true));
  }

  /// 關閉設定、打開工作目錄在這個副本裡的會話；沒有時帶著副本進入新會話首頁。
  void _openReplicaSession(Session? session) {
    final controller = SettingsScope.of(context);
    final openSession = controller.onOpenSession;
    final newSession = controller.onNewReplicaSession;
    if (session != null ? openSession == null : newSession == null) return;
    final close = SettingsLevel.of(context)?.onClose;
    if (close != null) {
      close();
    } else {
      Navigator.of(context).maybePop();
    }
    if (session != null) {
      openSession!(session);
    } else {
      newSession!(_replica);
    }
  }

  Future<void> _recheckPushes() async {
    if (_anyBusy || !_writable) return;
    setState(() {
      _rechecking = true;
      _actionError = null;
      _notice = null;
    });
    try {
      final pushes = await _poolApi().listReplicaPushes(_replica.id, recheck: true);
      if (!mounted) return;
      final stillUnknown = pushes.any((p) => p.needsRecheck);
      setState(() {
        _pushes = pushes;
        _pushesError = null;
        _rechecking = false;
        _noticeTone = stillUnknown ? MetricTone.neutral : MetricTone.success;
        _notice = stillUnknown ? '已完成查询，仍有推送结果待确认，可稍后重试。' : '已重新查询并更新写回结果。';
      });
      widget.onChanged?.call();
      unawaited(_load(silent: true));
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _rechecking = false;
        _actionError = '无法确认写回结果：${err is ApiError ? err.message : '$err'}';
      });
    }
  }

  Future<void> _removeReplica() async {
    if (_anyBusy || !_writable) return;
    setState(() {
      _removing = true;
      _actionError = null;
    });
    try {
      await _poolApi().removeReplica(_replica.id);
      if (!mounted) return;
      widget.onChanged?.call();
      closeLevel(context);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _removing = false;
        _actionError = err is ApiError ? err.message : '$err';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final controller = SettingsScope.of(context);
    final mobile = UiScale.mobileOf(context);
    final inSplit = SplitLevels.of(context) != null;
    Widget wrap(Widget body) => inSplit ? body : SettingsScroll(child: body);

    if (_loading && _pushes.isEmpty && _loadError == null) {
      return wrap(
        Padding(
          padding: EdgeInsets.symmetric(vertical: 40 * k),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 8 * k,
            children: [
              Spinner(size: 14 * k, color: c.mutedFg),
              Text('正在查询来源状态…', style: settingsNoteStyle(c)),
            ],
          ),
        ),
      );
    }

    final replica = _replica;
    final serverName = _serverName;
    final sourceConnected = _server != null ? _server!.connected && !replica.isDisconnected : !replica.isDisconnected;
    final hasPendingPush = replica.hasUnknownPush || _pushes.any((p) => p.needsRecheck);
    final latestPush = _pushes.isNotEmpty ? _pushes.first : replica.latestPush;
    final latestCommit = shortCommit(latestPush?.commit);
    final localHead = shortCommit(replica.head);
    final remoteHead = shortCommit(replica.remoteHead);
    final canFetch =
        _writable &&
        !_anyBusy &&
        replica.isCloned &&
        replica.isReady &&
        !replica.needsConfirmation &&
        !replica.isSourcePaused;
    final canClone =
        _writable &&
        !_anyBusy &&
        (replica.isNotCloned || replica.isRebuilt) &&
        !replica.isBlocked &&
        !replica.isDisconnected &&
        !replica.isRevoked;
    // 一鍵更新與推送（新後端才有）：本地沒有提交、單純落後來源時給「更新到最新」，有未提交的檔或未推送的提交時給
    // 「推送本地改动」；來源暫停時按鈕停用並說明原因；無共同歷史時引導切換分支（不提示合併）；已分叉時到會話合併。
    final local = replica.local;
    final localLines = poolLocalStatusLines(replica);
    final sourcePaused = replica.isSourcePaused;
    final unrelated = replica.isUnrelated && replica.isCloned && !replica.isRebuilt;
    final sourceSwitched = poolSourceBranchSwitched(replica) && replica.isCloned && !replica.isRebuilt;
    final switchTarget = unrelated ? replica.effectiveSourceBranch : (sourceSwitched ? replica.sourceBranch : null);
    final diverged = poolDiverged(replica) && replica.isCloned && !replica.isRebuilt;
    final canSync =
        _writable &&
        !_anyBusy &&
        replica.isCloned &&
        replica.isReady &&
        !replica.needsConfirmation &&
        !sourcePaused &&
        !unrelated &&
        !sourceSwitched;
    final canSwitch =
        _writable &&
        !_anyBusy &&
        replica.isCloned &&
        replica.isReady &&
        !replica.needsConfirmation &&
        !sourcePaused &&
        switchTarget != null;
    final showUpdate =
        replica.quickSync &&
        replica.hasUpdate &&
        replica.isCloned &&
        !replica.isRebuilt &&
        !diverged &&
        !unrelated &&
        !sourceSwitched &&
        !sourcePaused;
    final pushSummary =
        replica.quickSync && !replica.isRebuilt && !diverged && !unrelated && !sourceSwitched && !sourcePaused
        ? poolPushSummary(local)
        : null;
    final updatePrimary = showUpdate && !hasPendingPush;
    final space = controller.spaceFor(controller.viewed);
    final replicaSessions = space == null
        ? const <Session>[]
        : poolReplicaSessions(
            replica,
            space.sessions,
            (s) => sessionWorkPath(
              s.worktree,
              space.projects.where((p) => p.id == s.projectId).firstOrNull?.path,
              s.directory,
            ),
          );
    final session = replicaSessions.isEmpty ? null : replicaSessions.first;
    final canCreateSession =
        _writable && !controller.viewingRelay && !replica.isRevoked && controller.onNewReplicaSession != null;
    final canOpenSession = session != null
        ? controller.onOpenSession != null
        : controller.onNewReplicaSession != null && !controller.viewingRelay;
    Widget updateButton({required bool primary}) => TapButton(
      label: _updating ? '正在更新…' : '更新到最新',
      primary: primary,
      small: true,
      onPressed: canSync ? _updateReplica : null,
    );
    Widget pushButton({required bool primary}) => TapButton(
      label: _pushing ? '正在推送…' : '推送本地改动',
      primary: primary,
      small: true,
      onPressed: canSync ? _pushReplica : null,
    );
    // 到該副本的會話處理（結果的下一步、分叉時的合併）：有會話時打開，沒有時新建。
    Widget openSessionButton({bool primary = false}) => TapButton(
      label: session != null ? '打开会话' : '新建会话',
      primary: primary,
      small: true,
      onPressed: _anyBusy ? null : () => _openReplicaSession(session),
    );

    return wrap(
      SettingsSections(
        children: [
          if (_loadError != null)
            PoolNoticeBanner(
              tone: MetricTone.destructive,
              icon: TapIcon.circleAlert,
              title: '无法查询来源状态',
              body: _loadError!,
              trailing: TapButton(label: '重试', small: true, onPressed: _load),
            ),

          if (!_writable)
            PoolNoticeBanner(
              tone: MetricTone.brand,
              icon: TapIcon.info,
              body: controller.viewingRelay && controller.viewedName != null
                  ? '正在通过中转查看「${controller.viewedName}」的共享文件夹。取得本地副本、检查拉取、恢复关联与移除条目请直接连接该执行内核。'
                  : '取得本地副本、检查拉取、恢复关联与移除条目请直接连接该执行内核，当前为只读查看。',
            ),

          // 恢復關聯確認條（needsConfirmation=true）
          if (replica.needsConfirmation && !replica.isRevoked)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.triangleAlert,
              title: '来源执行内核已重新连接',
              body: '来源执行内核「$serverName」已重新连接。是否恢复此本地副本的同步关联？恢复前不会改动本地未提交或已分叉的文件；未确认前将保持离线暂停背景拉取。',
              trailing: _writable
                  ? TapButton(
                      label: _confirmingLink ? '正在恢复关联…' : '确认恢复关联',
                      primary: true,
                      small: true,
                      onPressed: _anyBusy ? null : () => _fetchReplica(confirm: true),
                    )
                  : null,
            ),

          // 依副本狀態顯示對應提示條
          if (replica.isBlocked)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.triangleAlert,
              title: 'A 端有待处理的冲突',
              body: '「$serverName」上的共享文件夹有待处理的写回冲突，拉取与推送已暂停。请前往「$serverName」处理冲突；处理前仍可在本地副本继续工作。',
            )
          else if (replica.isRebuilt)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.triangleAlert,
              title: '共享历史已重建',
              body: '「$serverName」上的共享文件夹已重建历史，需要重新取得本地副本。原有本地副本目录会改名保留在同一目录中，不会丢失本地文件。',
              trailing: _writable && _archivePrompt == null
                  ? TapButton(
                      label: _cloning ? '正在重新取得…' : '重新取得',
                      primary: true,
                      small: true,
                      onPressed: _anyBusy ? null : _cloneReplica,
                    )
                  : null,
            )
          else if (replica.isRevoked)
            PoolNoticeBanner(
              tone: MetricTone.neutral,
              icon: TapIcon.info,
              title: '已撤销访问',
              body: '「$serverName」已撤销此文件夹的共享访问。本地副本文件已保留，可继续在本地使用，但不再与来源同步。',
            )
          else if (replica.isDisconnected)
            PoolNoticeBanner(
              tone: MetricTone.neutral,
              icon: TapIcon.info,
              title: '连接已断开',
              body: replica.error != null && replica.error!.isNotEmpty
                  ? '${replica.error!}。离线期间本地副本不受影响，恢复连接后再检查或推送。'
                  : '与「$serverName」的连接已断开。离线期间本地副本不受影响，恢复连接后再检查或推送。',
            )
          else if (replica.state == 'paused' || replica.state == 'disabled' || replica.state == 'missing')
            PoolNoticeBanner(
              tone: replica.state == 'missing' ? MetricTone.warning : MetricTone.neutral,
              icon: replica.state == 'missing' ? TapIcon.triangleAlert : TapIcon.info,
              title: poolReplicaStateLabel(replica.state, serverName: serverName),
              body: replica.error != null && replica.error!.isNotEmpty ? replica.error! : '当前无法与来源同步，恢复后可重新检查。',
            )
          else if (sourcePaused)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.triangleAlert,
              title: poolSourcePausedText(serverName, syncState: replica.sourceState),
              body: isPoolSyncPausedNoGit(replica.sourceState)
                  ? '「$serverName」上的共享文件夹找不到 .git，已暂停拉取与推送。请在「$serverName」放回 .git 或重建共享历史后再继续同步。'
                  : replica.sourceState != null && !isPoolSyncPausedDetachedOrRebase(replica.sourceState)
                  ? '「$serverName」已暂停此文件夹的同步，拉取与推送暂不可用。恢复后可继续同步。'
                  : '来源文件夹当前处于游离状态或正在变基，已暂停拉取与推送。请先在「$serverName」切换回分支后再继续同步。',
            )
          else if (unrelated)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.triangleAlert,
              title: '本地分支与来源没有共同历史',
              body: poolUnrelatedText(replica.effectiveSourceBranch),
              trailing: _writable
                  ? PoolBranchButton(
                      label: _switching ? '正在切换…' : '切换到 ${replica.effectiveSourceBranch}',
                      primary: true,
                      maxWidth: 260,
                      onPressed: canSwitch ? () => _switchReplicaBranch(replica.effectiveSourceBranch) : null,
                    )
                  : null,
            )
          else if (sourceSwitched)
            PoolNoticeBanner(
              tone: MetricTone.brand,
              icon: TapIcon.gitBranch,
              title: '来源已切换到 ${replica.sourceBranch}',
              body: '本地副本当前在 ${replica.branch}。切换分支会保留本地其他分支；有未提交的改动时，可能需要先提交。',
              trailing: _writable
                  ? PoolBranchButton(
                      label: _switching ? '正在切换…' : '切换到 ${replica.sourceBranch}',
                      primary: true,
                      maxWidth: 260,
                      onPressed: canSwitch ? () => _switchReplicaBranch(replica.sourceBranch!) : null,
                    )
                  : null,
            ),

          if (_archivePrompt != null && _writable)
            PoolBranchChoiceCard.archive(
              archivePrompt: _archivePrompt!,
              archiveUpdated: _archivePromptUpdated,
              busy: _cloning,
              error: _archiveError,
              onArchiveConfirm: () => unawaited(_cloneReplica(archiveConfirm: _archivePrompt!.toConfirm())),
              onCancel: () => setState(() {
                _archivePrompt = null;
                _archivePromptUpdated = false;
                _archiveError = null;
              }),
            ),
          if (_notice != null) PoolNoticeBanner(tone: _noticeTone, icon: TapIcon.info, body: _notice!),
          if (_actionError != null) FormError(_actionError!),

          // 同步概覽卡
          SettingsSection(
            title: '同步概览',
            children: [
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                child: Row(
                  spacing: 8 * k,
                  children: [
                    Expanded(child: Text('来源执行内核', style: settingsTitleStyle(c))),
                    Text(
                      serverName,
                      style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                    ),
                    MetricPill(
                      text: sourceConnected ? '已连接' : '连接已断开',
                      tone: sourceConnected ? MetricTone.success : MetricTone.neutral,
                      dot: sourceConnected,
                      compact: true,
                    ),
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                child: Row(
                  spacing: 8 * k,
                  children: [
                    Text('共享文件夹', style: settingsTitleStyle(c)),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: Wrap(
                          spacing: 6 * k,
                          runSpacing: 4 * k,
                          alignment: WrapAlignment.end,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              replica.name,
                              style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                            ),
                            PoolReplicaPill(state: replica.state, serverName: serverName),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6 * k,
                  children: [
                    Row(
                      spacing: 8 * k,
                      children: [
                        Expanded(child: Text('本地副本路径', style: settingsTitleStyle(c))),
                        TapButton(label: _copied ? '已复制' : '复制', small: true, onPressed: _copyPath),
                      ],
                    ),
                    Text(replica.path, style: TapText.mono(11.6071, height: 17.5, color: c.fg2)),
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                child: Row(
                  spacing: 8 * k,
                  children: [
                    Expanded(child: Text('本地分支与提交', style: settingsTitleStyle(c))),
                    if (!replica.isCloned)
                      Text('尚未取得本地副本', style: settingsNoteStyle(c))
                    else if (replica.branch != null && replica.branch!.isNotEmpty)
                      PoolBranchBadge(
                        branch: replica.branch,
                        versioned: replica.sourceVersioned,
                        suffix: localHead.isNotEmpty ? ' · $localHead' : null,
                        compact: false,
                      )
                    else
                      Text(
                        localHead.isNotEmpty ? localHead : '已取得',
                        style: TapText.mono(11.6071, height: 17.0, color: c.fg2),
                      ),
                  ],
                ),
              ),
              if (sourcePaused || (replica.sourceBranch != null && replica.sourceBranch!.isNotEmpty))
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                  child: Row(
                    spacing: 8 * k,
                    children: [
                      Expanded(child: Text('来源分支', style: settingsTitleStyle(c))),
                      if (sourcePaused)
                        Text(
                          isPoolSyncPausedNoGit(replica.sourceState)
                              ? '未找到原 Git 仓库'
                              : replica.sourceState != null && !isPoolSyncPausedDetachedOrRebase(replica.sourceState)
                              ? '已暂停同步'
                              : '不在任何分支上',
                          style: settingsNoteStyle(c).copyWith(color: c.warning),
                        )
                      else
                        PoolBranchBadge(
                          branch: replica.sourceBranch,
                          versioned: replica.sourceVersioned,
                          compact: false,
                        ),
                    ],
                  ),
                ),
              if (localLines.isNotEmpty)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 8 * k,
                    children: [
                      Text('本地状态', style: settingsTitleStyle(c)),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          spacing: 2 * k,
                          children: [
                            for (final line in localLines)
                              Text(
                                line,
                                textAlign: TextAlign.end,
                                style: settingsNoteStyle(c).copyWith(color: c.fg2),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6 * k,
                  children: [
                    Row(
                      spacing: 8 * k,
                      children: [
                        Expanded(child: Text('来源快照与更新', style: settingsTitleStyle(c))),
                        if (remoteHead.isNotEmpty)
                          Text(remoteHead, style: TapText.mono(11.6071, height: 17.0, color: c.fg2)),
                        if (sourcePaused)
                          Text('已暂停同步', style: settingsNoteStyle(c).copyWith(color: c.warning))
                        else if (replica.hasUpdate)
                          const MetricPill(text: '有新版本', tone: MetricTone.brand, compact: true)
                        else if (replica.isCloned)
                          Text('暂无更新', style: settingsNoteStyle(c)),
                      ],
                    ),
                    // 只在不能一鍵完成時引導處理：無共同歷史（引導切換分支，不提示合併）、舊後端或已分叉；來源暫停已在頁首橫幅說明。
                    if (unrelated)
                      Text(poolUnrelatedText(replica.effectiveSourceBranch), style: settingsNoteStyle(c))
                    else if (!sourcePaused && replica.hasUpdate && !replica.quickSync)
                      Text(
                        '来源有新版本（origin/${replica.displayBranch} 已更新），请在会话或右侧栏「Git」中拉取或合并，本页不会覆盖本地未提交的改动。',
                        style: settingsNoteStyle(c),
                      )
                    else if (diverged)
                      Text(poolDivergedText, style: settingsNoteStyle(c)),
                  ],
                ),
              ),
              if (replica.checkedAt != null && replica.checkedAt! > 0)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                  child: Row(
                    spacing: 8 * k,
                    children: [
                      Expanded(child: Text('最近检查', style: settingsTitleStyle(c))),
                      Text(formatPoolTime(replica.checkedAt!), style: settingsNoteStyle(c)),
                    ],
                  ),
                ),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                child: Row(
                  spacing: 8 * k,
                  children: [
                    Text('最近推送', style: settingsTitleStyle(c)),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: latestPush == null
                            ? Text('尚未推送', style: settingsNoteStyle(c))
                            : Wrap(
                                spacing: 6 * k,
                                runSpacing: 4 * k,
                                alignment: WrapAlignment.end,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  if (latestCommit.isNotEmpty)
                                    Text(latestCommit, style: TapText.mono(11.6071, height: 17.0, color: c.fg2)),
                                  PoolPushPill(
                                    state: latestPush.state,
                                    serverName: serverName,
                                    resolution: latestPush.resolution,
                                  ),
                                  if (latestPush.items != null)
                                    Text('${latestPush.items} 项改动', style: settingsNoteStyle(c)),
                                ],
                              ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),

          // 關聯會話卡（列出此副本底下的所有會話，可直接點擊開啟或新建）
          SettingsSection(
            title: replicaSessions.isEmpty ? '关联会话' : '关联会话（${replicaSessions.length}）',
            children: [
              if (replicaSessions.isEmpty)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                  child: Row(
                    spacing: 8 * k,
                    children: [
                      Expanded(child: Text('暂无关联会话', style: settingsNoteStyle(c))),
                      if (canCreateSession)
                        TapButton(
                          label: '新建会话',
                          small: true,
                          onPressed: _anyBusy ? null : () => _openReplicaSession(null),
                        ),
                    ],
                  ),
                )
              else ...[
                for (final item in replicaSessions)
                  _ReplicaSessionRow(
                    session: item,
                    onTap: controller.onOpenSession == null ? null : () => _openReplicaSession(item),
                  ),
                if (canCreateSession)
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: TapButton(
                        label: '新建会话',
                        small: true,
                        onPressed: _anyBusy ? null : () => _openReplicaSession(null),
                      ),
                    ),
                  ),
              ],
            ],
          ),

          // 更新或推送的結果（帶下一步），緊貼在「同步操作」上方。
          if (_writable && _outcome != null)
            _OutcomeBanner(outcome: _outcome!, next: _outcome!.needsGit && canOpenSession ? openSessionButton() : null),

          // 同步操作區
          if (_writable)
            SettingsSection(
              title: '同步操作',
              children: [
                if (!replica.isCloned || replica.isRebuilt)
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                    child: _ActionLine(
                      mobile: mobile,
                      description: replica.isRebuilt
                          ? '重新从「$serverName」取得共享文件夹，旧的本地副本目录会改名保留。'
                          : '从「$serverName」取得此共享文件夹到本地受管副本目录。',
                      button: TapButton(
                        label: _cloning
                            ? (replica.isRebuilt ? '正在重新取得…' : '正在取得…')
                            : (replica.isRebuilt ? '重新取得' : '取得本地副本'),
                        primary: true,
                        small: true,
                        onPressed: canClone ? _cloneReplica : null,
                      ),
                    ),
                  )
                else ...[
                  if (sourcePaused) ...[
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                      child: _ActionLine(
                        mobile: mobile,
                        description: '从「$serverName」取得最新版本并快进本地副本，不会覆盖本地未提交的改动。',
                        button: updateButton(primary: false),
                      ),
                    ),
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                      child: _ActionLine(
                        mobile: mobile,
                        description: '将本地未提交或未推送的改动推送回「$serverName」。',
                        button: pushButton(primary: false),
                      ),
                    ),
                  ],
                  if (showUpdate)
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                      child: _ActionLine(
                        mobile: mobile,
                        description: '从「$serverName」取得最新版本并快进本地副本，不会覆盖本地未提交的改动。',
                        button: updateButton(primary: updatePrimary),
                      ),
                    ),
                  // 本地與來源各有新的提交：更新與推送都完成不了，到該副本的會話合併。
                  if (diverged && canOpenSession)
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                      child: _ActionLine(
                        mobile: mobile,
                        description: '在该副本的会话中合并来源的新提交，完成后可在本页推送本地改动。',
                        button: openSessionButton(primary: !hasPendingPush),
                      ),
                    ),
                  if (pushSummary != null)
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                      child: _PushBlock(
                        mobile: mobile,
                        description: local!.dirty > 0
                            ? '将本地改动推送回「$serverName」：$pushSummary。未提交的改动会先全部提交。'
                            : '将本地改动推送回「$serverName」：$pushSummary。',
                        message: local.dirty > 0 ? _pushMessage : null,
                        button: pushButton(primary: !hasPendingPush && !updatePrimary),
                      ),
                    ),
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                    child: _ActionLine(
                      mobile: mobile,
                      description: '从来源获取最新提交到 origin/${replica.displayBranch} 并更新状态，不会覆盖本地工作区未提交的修改或分叉分支。',
                      button: TapButton(
                        label: _fetching ? '正在拉取最新改动…' : '检查并拉取最新改动',
                        primary:
                            !hasPendingPush &&
                            replica.hasUpdate &&
                            !showUpdate &&
                            !diverged &&
                            switchTarget == null &&
                            !sourcePaused,
                        small: true,
                        onPressed: canFetch ? () => _fetchReplica(confirm: false) : null,
                      ),
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                    child: _ActionLine(
                      mobile: mobile,
                      description: hasPendingPush
                          ? '存在结果待确认的推送。此操作仅向来源查询写回状态，绝不自动重新推送。'
                          : '向来源重新核对未确认推送的写回状态，绝不自动重新推送。',
                      button: Semantics(
                        container: true,
                        button: true,
                        label: latestCommit.isNotEmpty ? '重新查询提交 $latestCommit 的写回结果' : '重新查询写回结果',
                        excludeSemantics: true,
                        onTap: _anyBusy ? null : _recheckPushes,
                        child: TapButton(
                          label: _rechecking ? '正在查询写回结果…' : '重新查询写回结果',
                          primary: hasPendingPush,
                          small: true,
                          onPressed: _anyBusy ? null : _recheckPushes,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),

          // 推送紀錄卡
          SettingsSection(
            title: _pushes.isEmpty ? '推送记录' : '推送记录（${_pushes.length}）',
            children: [
              if (_pushesError != null)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                  child: Row(
                    spacing: 8 * k,
                    children: [
                      Expanded(child: FormError('无法读取推送记录：$_pushesError')),
                      TapButton(label: '重试', small: true, onPressed: _load),
                    ],
                  ),
                )
              else if (_pushes.isEmpty)
                const SettingsEmptyState('尚未向来源执行内核推送改动')
              else
                for (final push in _pushes) _PushHistoryRow(push: push, serverName: serverName),
            ],
          ),

          // 移除條目（保留本地檔案）
          if (_writable) ...[
            SizedBox(height: 8 * k),
            SettingsSection(
              title: '移除条目',
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                  child: _askingRemove
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 10 * k,
                          children: [
                            Text(
                              '仅从列表移除「${replica.name}」的共享条目与推送记录，不会删除本地副本目录（${replica.path}）中的任何文件。',
                              style: TapText.sans(12.0714, height: 18.0, color: c.fg),
                            ),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              spacing: 8 * k,
                              children: [
                                TapButton(
                                  label: '取消',
                                  small: true,
                                  onPressed: _removing ? null : () => setState(() => _askingRemove = false),
                                ),
                                ArmedDangerButton(
                                  label: _removing ? '正在移除…' : '确认移除条目',
                                  onPressed: _removing ? null : _removeReplica,
                                ),
                              ],
                            ),
                          ],
                        )
                      : _ActionLine(
                          mobile: mobile,
                          description: '仅删除此共享条目与同步记录，保留本地副本目录中的全部文件。',
                          button: TapButton(
                            label: '移除条目（保留本地文件）',
                            quietDanger: true,
                            small: true,
                            onPressed: _anyBusy ? null : () => setState(() => _askingRemove = true),
                          ),
                        ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _ActionLine extends StatelessWidget {
  const _ActionLine({required this.mobile, required this.description, required this.button});

  final bool mobile;
  final String description;
  final Widget button;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    if (mobile) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Text(description, style: TapText.sans(12.0714, height: 18.0, color: c.fg2)),
          button,
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      spacing: 10 * k,
      children: [
        Expanded(
          child: Text(description, style: TapText.sans(12.0714, height: 18.0, color: c.fg2)),
        ),
        button,
      ],
    );
  }
}

/// 更新或推送的結果：成功綠、一般灰、要處理琥珀、失敗紅；[next] 是下一步的按鈕，結果帶 `guide` 時另寫一行處理說明。
class _OutcomeBanner extends StatelessWidget {
  const _OutcomeBanner({required this.outcome, this.next});

  final PoolActionOutcome outcome;
  final Widget? next;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return PoolNoticeBanner(
      live: true,
      tone: switch (outcome.tone) {
        PoolOutcomeTone.success => MetricTone.success,
        PoolOutcomeTone.neutral => MetricTone.neutral,
        PoolOutcomeTone.warning => MetricTone.warning,
        PoolOutcomeTone.error => MetricTone.destructive,
      },
      icon: switch (outcome.tone) {
        PoolOutcomeTone.success => TapIcon.circleCheck,
        PoolOutcomeTone.neutral => TapIcon.info,
        PoolOutcomeTone.warning => TapIcon.triangleAlert,
        PoolOutcomeTone.error => TapIcon.circleAlert,
      },
      title: outcome.title,
      body: outcome.text,
      extra: outcome.guide == null ? null : Text(outcome.guide!, style: settingsNoteStyle(c)),
      trailing: next,
    );
  }
}

/// 「推送本地改动」：摘要、提交說明（有未提交的檔時才有，可留空）與按鈕；按鈕排在輸入框後面。
class _PushBlock extends StatelessWidget {
  const _PushBlock({required this.mobile, required this.description, required this.message, required this.button});

  final bool mobile;
  final String description;
  final TextEditingController? message;
  final Widget button;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final field = message;
    if (field == null) return _ActionLine(mobile: mobile, description: description, button: button);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        Text(description, style: TapText.sans(12.0714, height: 18.0, color: c.fg2)),
        LabeledField(label: '提交说明（可留空）', controller: field, placeholder: '留空时使用默认说明'),
        Align(alignment: mobile ? Alignment.centerLeft : Alignment.centerRight, child: button),
      ],
    );
  }
}

class _PushHistoryRow extends StatelessWidget {
  const _PushHistoryRow({required this.push, required this.serverName});

  final PoolPush push;
  final String serverName;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final commit = shortCommit(push.commit);
    final time = formatPoolTime(push.updatedAt > 0 ? push.updatedAt : push.createdAt);
    final rawMsg = push.message?.trim() ?? '';
    final msg = push.state == 'not_received' && rawMsg.isNotEmpty && !rawMsg.contains('未改动')
        ? '$rawMsg（A 端目录与提交未改动）'
        : rawMsg;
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
              PoolPushPill(state: push.state, serverName: serverName, resolution: push.resolution),
              if (commit.isNotEmpty) Text(commit, style: TapText.mono(11.6071, height: 17.0, color: c.fg)),
              if (push.items != null)
                Text('${push.items} 项改动', style: TapText.sans(11.1429, height: 16.5, color: c.fg2)),
              Text(time, style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
            ],
          ),
          if (msg.isNotEmpty)
            Text(
              msg,
              style: TapText.sans(
                11.6071,
                height: 17.0,
                color: push.state == 'not_received' ? c.destructive : c.mutedFg,
              ),
            ),
        ],
      ),
    );
  }
}

class _ReplicaSessionRow extends StatelessWidget {
  const _ReplicaSessionRow({required this.session, this.onTap});

  final Session session;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final running = session.status == 'running';
    final title = displayTitle(session);
    final agent = agentNameOf(session.agent);
    final stateText = running ? '运行中' : '已结束';
    final time = session.createdAt > 0 ? relativeTime(session.createdAt, DateTime.now().millisecondsSinceEpoch) : '';
    final meta = [agent, stateText, if (time.isNotEmpty) time].join(' · ');
    final label = '打开会话 $title，$meta';

    final content = ConstrainedBox(
      constraints: BoxConstraints(minHeight: 48 * k),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
        child: Row(
          spacing: 10 * k,
          children: [
            Container(
              width: 7 * k,
              height: 7 * k,
              decoration: BoxDecoration(color: running ? c.success : c.mutedFg, shape: BoxShape.circle),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2 * k,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(12.5357, height: 18.0, weight: FontWeight.w500, color: c.fg),
                  ),
                  Text(
                    meta,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.1429, height: 16.0, color: c.mutedFg),
                  ),
                ],
              ),
            ),
            if (onTap != null) TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
          ],
        ),
      ),
    );

    if (onTap == null) return content;
    return FocusTap(
      onTap: onTap,
      radius: 0,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: label,
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: content),
      ),
    );
  }
}
