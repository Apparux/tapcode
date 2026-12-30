// 團隊協作的客戶端狀態管理：對接後端 `/api/v1/teams`，支援增量時間線拉取、訊息發送、任務重試／轉派與團隊歸檔。
import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/answered_wait.dart' show AnsweredWait, answeredGrace;
import '../logic/approval_flow.dart' show ApprovalFailureKind, Decision, approvalBody, approvalFailure;
import '../logic/send_confirm.dart' show confirmUnknownSend, teamMessageLanded;
import '../logic/team.dart';
import '../logic/team_rules.dart';
import 'workspace.dart';

/// 新建團隊要建在哪一台：專案所屬的那一台（照各台的專案清單找，其他伺服器的專案 ID 只在那一台的清單裡）；沒指定或找不到
/// 時是第一台（本機）。
ServerSpace? teamSpaceFor(List<ServerSpace> spaces, String? projectId) {
  if (projectId != null) {
    for (final space in spaces) {
      if (space.projects.any((project) => project.id == projectId)) return space;
    }
  }
  return spaces.firstOrNull;
}

/// 在指定伺服器建立新團隊並立即寫入該伺服器的團隊清單。
/// [watchdogProfile] 只在後端宣告 `capabilities.teamWatchdog` 時傳入（舊後端不送此欄）。
Future<TeamDetail> createTeamOnSpace(
  ServerSpace space, {
  required String projectId,
  required String name,
  required bool autoWorktree,
  required List<TeamDraftMember> members,
  int idleSleepMinutes = 10,
  String? watchdogProfile,
  Map<String, int> defaultContextWindows = const {},
}) async {
  final body = await space.api.post<Map<String, dynamic>>('/teams', {
    'projectId': projectId,
    'name': name.trim(),
    'autoWorktree': autoWorktree,
    'idleSleepMinutes': idleSleepMinutes,
    'watchdogProfile': ?watchdogProfile,
    'members': [for (final member in members) member.toJson(defaultContextWindows: defaultContextWindows)],
  });
  final detail = TeamDetail.fromJson(body, server: space.group);
  space.putTeam(detail.summary);
  return detail;
}

/// 將既有派出子會話的單會話升級為團隊視圖。
Future<TeamDetail> upgradeSessionToTeam(ServerSpace space, String sessionId, {String? name}) async {
  final body = await space.api.post<Map<String, dynamic>>('/teams/from-session/${Uri.encodeComponent(sessionId)}', {
    if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
  });
  final detail = TeamDetail.fromJson(body, server: space.group);
  space.putTeam(detail.summary);
  return detail;
}

/// 單一團隊頁面的狀態控制器：自動跟隨 `ServerSpace` 的 `teams` 推送拉取最新增量事件。
///
/// 打開時讀最新的一頁（往前翻用 [loadOlder]），之後一律增量讀取、拿滿一頁就接著讀；讀取中做了操作時讀完再讀一次，
/// 收到推送時只有這次沒讀到的才再讀；摘要照後端的修訂號比新舊，晚到的舊摘要不蓋掉新的。
///
/// 只有常用的資料（摘要、未結束的任務、開著的需求與批次、時間線）跟著推送更新，而且只傳有變動的任務；已結束的任務一頁一頁讀
/// （[loadEndedTasks]），角色說明全文與評價在打開成員詳情時才讀。舊的執行內核不認得 `slim`，照舊給全部。
class TeamController extends ChangeNotifier {
  TeamController({required this.space, required this.teamId, TeamDetail? initial, bool autoLoad = true})
    : _autoLoad = autoLoad {
    if (initial != null) {
      summary = initial.summary;
      _detailBatches = initial.summary.batches;
      _takeTasks(initial);
      events = applyApprovalResolutions(initial.events);
      hasOlder = initial.hasOlder;
      _lastSeq = events.isEmpty ? initial.summary.lastSeq : events.last.seq;
      loaded = true;
    } else {
      summary = space.teams.where((item) => item.id == teamId).firstOrNull;
      if (!autoLoad) _lastSeq = summary?.lastSeq ?? 0;
    }
    _syncLeaderTermDetail(summary);
    space.addListener(_spaceChanged);
    if (autoLoad) unawaited(refresh(incremental: initial != null));
  }

  final ServerSpace space;
  final String teamId;
  final bool _autoLoad;

  TeamSummary? summary;

  /// 團隊詳情（`GET /teams/{id}`）帶回的全部批次清單（含已合入、已取消的歷史批次）；尚未讀到詳情時為 null。
  /// 推送與團隊清單的 [TeamSummary.batches] 只帶開發中、整合中的批次，更新 [summary] 時不可覆蓋已知的歷史批次。
  List<TeamBatch>? _detailBatches;

  /// 供檢查器任務分組使用的完整批次清單：以詳情讀到的全部批次為底，用較新摘要中開著的批次更新同編號項目或補上新開批次；
  /// 尚未讀到詳情時回退至 [fallback]（或 [summary]）的批次清單。
  List<TeamBatch> batchesFor([TeamSummary? fallback]) {
    final full = _detailBatches;
    final open = (fallback ?? summary)?.batches;
    if (full == null) return open ?? const [];
    if (open == null || open.isEmpty) return full;
    final openById = {for (final batch in open) batch.id: batch};
    return [
      for (final batch in full)
        switch (openById.remove(batch.id)) {
          final newer? when newer.updatedAt >= batch.updatedAt => newer,
          _ => batch,
        },
      ...openById.values,
    ];
  }

  List<TeamBatch> get batches => batchesFor();

  /// 手上知道的任務（由舊到新）：未結束的全部，加上時間線提到的與讀過的已結束任務，供照編號查名稱與狀態。已結束的不齊全，
  /// 數量一律取 [TeamSummary.stats]、[doneTasks] 與 [cancelledTasks]，不可用這一份去數。
  List<TeamTask> tasks = const [];

  /// 未結束的任務（由舊到新，一定齊全）。
  List<TeamTask> get openTasks => _slim == null
      ? [
          for (final task in tasks)
            if (!task.ended) task,
        ]
      : [..._open.values];

  /// 後端給的是精簡詳情：已結束的任務要用 [loadEndedTasks] 一頁一頁讀。false 時 [tasks] 就是全部任務（舊的執行內核）。
  bool get pagedHistory => _slim != null;

  /// 已完成、已取消的任務數與開著的批次進度（精簡詳情才有）。
  TeamSlimTasks? get taskCounts => _slim;

  TeamSlimTasks? _slim;
  final Map<String, TeamTask> _open = <String, TeamTask>{};
  final Map<String, TeamTask> _ended = <String, TeamTask>{};
  final Map<String, TeamBatch> _endedBatches = <String, TeamBatch>{};
  List<TeamEvent> events = const [];
  TeamChangesReport? changes;
  bool loadingChanges = false;
  bool merging = false;

  /// 讀取「分支改动」失敗的原因（讀到了是 null）：跟「沒有 worktree 分支」分開顯示。
  String? changesError;

  /// 正在送出的審批：審批 ID → 按下的是哪一顆（`allow`、`allowSession`、`deny`、`explain`、`answer`、`terminal`），
  /// 那一顆轉圈、其他的先按不下（跟會話頁的 `Approving` 一樣）。
  final Map<String, String> decidingApprovals = <String, String>{};
  final Set<String> wakingMembers = <String>{};

  /// 正在送出啟動信任確認（`/trust`、`/trust-hooks`）的成員會話 ID 集合（防重複點擊）。
  final Set<String> trustingMembers = <String>{};

  /// 統籌頁剛答過審批或啟動信任的成員會話寬限紀錄（記錄答題當下的 `cli.since`，在 [answeredGrace] 內
  /// 忽略同一次 `cli.state == 'waiting'`，避免處理完後瞬間閃回信任卡或「终端菜单待选择」）。
  final Map<String, AnsweredWait> answeredMemberWaits = <String, AnsweredWait>{};

  /// 統籌頁剛答過的審批 ID（在會話快照清掉 `session.approval` 前於 [answeredGrace] 內排除重複合成）。
  final Set<String> answeredApprovalIds = <String>{};

  final Map<String, Timer> _answeredWaitTimers = <String, Timer>{};
  final Map<String, Timer> _answeredApprovalTimers = <String, Timer>{};

  /// 紀錄在統籌頁回應某成員審批或啟動信任時的 `cli.since`，於 [answeredGrace] 內抑制舊狀態殘留。
  void _recordAnsweredWait(String sessionId, {String? approvalId}) {
    if (_disposed) return;
    final session = space.sessions.where((s) => s.id == sessionId).firstOrNull;
    final since = session?.cli?.state == 'waiting' ? session?.cli?.since : null;
    answeredMemberWaits[sessionId] = AnsweredWait(since: since);
    _answeredWaitTimers.remove(sessionId)?.cancel();
    _answeredWaitTimers[sessionId] = Timer(answeredGrace, () {
      _answeredWaitTimers.remove(sessionId);
      if (_disposed || answeredMemberWaits.remove(sessionId) == null) return;
      notifyListeners();
    });
    if (approvalId != null && approvalId.isNotEmpty) {
      answeredApprovalIds.add(approvalId);
      _answeredApprovalTimers.remove(approvalId)?.cancel();
      _answeredApprovalTimers[approvalId] = Timer(answeredGrace, () {
        _answeredApprovalTimers.remove(approvalId);
        if (_disposed || !answeredApprovalIds.remove(approvalId)) return;
        notifyListeners();
      });
    }
  }

  /// 正在處理的任務：任務 ID → 動作（`retry`、`reassign`、`stop`、`cancel`、`resend`、`remind`）。同一個任務一次只送一個，連點不會送兩次。
  final Map<String, String> taskActions = <String, String>{};

  /// 正在讀取「查看最后回复」的事故 ID 集合（唯讀查詢，防連點）。
  final Set<String> loadingLastReplies = <String>{};

  /// 各看守事故最近一次操作被拒絕或失敗的錯誤原因（`incidentId` → 簡體中文原因），供仍在畫面上的卡片就地呈現。
  final Map<String, String> watchdogErrors = <String, String>{};
  final Map<String, ({String attemptId, String deliveryState})> _watchdogErrorContext = {};

  static final _watchdogRng = math.Random();
  int _watchdogRequestSeq = 0;

  /// 每次明確點擊看守動作時產生唯一 `requestId`（加隨機後綴避免多裝置同毫秒撞號，同一點擊跨確認沿用）。
  String nextWatchdogRequestId() {
    final nonce = _watchdogRng.nextInt(0x7fffffff).toRadixString(16).padLeft(8, '0');
    return 'wd_${clock.now().microsecondsSinceEpoch}_${++_watchdogRequestSeq}_$nonce';
  }

  TeamAttention? _findCurrentAttention(String incidentId) {
    for (final task in tasks) {
      if (task.status != 'done' && task.status != 'cancelled' && task.attention?.id == incidentId) {
        return task.attention;
      }
    }
    for (final ev in latestWatchdogOnly(events)) {
      if (ev.incidentId == incidentId) {
        final tid = ev.taskId ?? ev.watchdogAttention?.taskId;
        final known = (tid != null && tid.isNotEmpty) ? tasks.where((t) => t.id == tid).firstOrNull : null;
        return resolveWatchdogEventAttention(ev, known);
      }
    }
    return null;
  }

  void _recordWatchdogError(String incidentId, String message) {
    final att = _findCurrentAttention(incidentId);
    if (att == null) return;
    watchdogErrors[incidentId] = message;
    _watchdogErrorContext[incidentId] = (attemptId: att.attemptId, deliveryState: att.deliveryState);
  }

  /// 任務或事件刷新後對帳清理已解除或狀態已推進（`attemptId`／`deliveryState` 變更）的看守錯誤訊息。
  void _reconcileWatchdogErrors() {
    if (watchdogErrors.isEmpty) return;
    final toRemove = <String>[];
    for (final incId in watchdogErrors.keys.toList()) {
      final att = _findCurrentAttention(incId);
      if (att == null) {
        toRemove.add(incId);
        continue;
      }
      final ctx = _watchdogErrorContext[incId];
      if (ctx == null) continue;
      if (att.attemptId != ctx.attemptId || att.deliveryState != ctx.deliveryState) {
        toRemove.add(incId);
      }
    }
    for (final id in toRemove) {
      watchdogErrors.remove(id);
      _watchdogErrorContext.remove(id);
    }
  }

  /// 目前任期的統籌交接詳情（由 `GET /teams/{id}/leader-leave/{termId}` 按需讀取）。
  TeamLeaderTermDetail? leaderTermDetail;
  bool loadingLeaderTerm = false;
  String? leaderTermError;
  String? _lastSeenLeaderTermId;
  int _leaderLeaveRequestSeq = 0;
  String? _autoLoadedOverdueKey;
  String? _syncedLeaderTermKey;
  String? _loadedLeaderHandoffStage;

  /// 最近一次統籌休假任期 ID（優先取後端摘要的 `lastLeaderTermId`，次取進行中任期，最後以本控制器曾見過的任期 ID 保底）。
  String? get lastLeaderTermId {
    final fromSummary = summary?.lastLeaderTermId;
    if (fromSummary != null && fromSummary.isNotEmpty) return fromSummary;
    final active = summary?.leaderVacation?.id;
    if (active != null && active.isNotEmpty) return active;
    return _lastSeenLeaderTermId;
  }

  /// 產生統籌休假寫入請求的冪等鍵（同一操作重試沿用同鍵，新操作重新產生）。
  String nextLeaderLeaveRequestId() {
    final nonce = _watchdogRng.nextInt(0x7fffffff).toRadixString(16).padLeft(8, '0');
    return 'll_${clock.now().microsecondsSinceEpoch}_${++_leaderLeaveRequestSeq}_$nonce';
  }

  String _leaderTermSyncKey(TeamLeaderVacation vac) =>
      '${vac.id}:${vac.phase}:${vac.revision}:${vac.until}:${vac.handoffRevision}:${vac.handoffStage ?? ''}';

  /// 任期切換或休假結束時清除舊詳情；同一任期與摘要不一致（`until`、`revision`、`phase`、
  /// `handoffRevision` 任一過期，或 `handoffStage` 推進）時保留既有詳情並自動重讀，避免詳情頁空白；
  /// 若已到回歸時間且仍處於 `active`，主動讀取一次詳情以取得到期忙碌原因。
  void _syncLeaderTermDetail(TeamSummary? next) {
    final nextLastTermId = next?.lastLeaderTermId;
    if (nextLastTermId != null && nextLastTermId.isNotEmpty) {
      _lastSeenLeaderTermId = nextLastTermId;
    }
    final vac = next?.leaderVacation;
    if (vac != null && vac.id.isNotEmpty) {
      _lastSeenLeaderTermId = vac.id;
    }
    if (vac == null || vac.id.isEmpty) {
      // 休假結束後若目前快取已是歷史已結束任期（查看最近交接詳情），輪詢到 leaderVacation == null 時保留不清空；
      // 若快取仍是先前進行中任期，則照舊清除使開啟中的對話框提示「该任期已结束」。
      final detail = leaderTermDetail;
      final keepEndedHistory =
          detail != null &&
          detail.termId == lastLeaderTermId &&
          (detail.endedAt != null || detail.phase == 'ended' || detail.phase == 'cancelled');
      if (!keepEndedHistory) {
        leaderTermDetail = null;
        leaderTermError = null;
      }
      _autoLoadedOverdueKey = null;
      _syncedLeaderTermKey = null;
      _loadedLeaderHandoffStage = null;
      return;
    }
    final detail = leaderTermDetail;
    if (detail != null && detail.termId != vac.id) {
      leaderTermDetail = null;
      leaderTermError = null;
      _autoLoadedOverdueKey = null;
      _syncedLeaderTermKey = null;
      _loadedLeaderHandoffStage = null;
    } else if (detail != null &&
        (isLeaderTermDetailStale(detail, vac) ||
            (vac.handoffStage != null && vac.handoffStage != _loadedLeaderHandoffStage))) {
      // 同一任期與摘要不一致或 handoffStage 推進：保留舊詳情不清空，依狀態鍵去重觸發重讀。
      _autoLoadedOverdueKey = null;
      final syncKey = _leaderTermSyncKey(vac);
      if (_syncedLeaderTermKey != syncKey && !loadingLeaderTerm) {
        _syncedLeaderTermKey = syncKey;
        unawaited(loadLeaderLeaveTerm(vac.id).then((_) {}, onError: (_) {}));
      }
      return;
    }
    if (teamLeaderLeaveSupported(space.capabilities) && vac.isActive && vac.until != null) {
      final nowMs = clock.now().millisecondsSinceEpoch;
      if (nowMs >= vac.until!) {
        final key = '${vac.id}:${vac.until}:${vac.revision}';
        if (_autoLoadedOverdueKey != key && !loadingLeaderTerm) {
          _autoLoadedOverdueKey = key;
          unawaited(loadLeaderLeaveTerm(vac.id).then((_) {}, onError: (_) {}));
        }
      }
    }
  }

  /// 正在保存團隊設定、正在歸檔。
  bool saving = false;
  bool archiving = false;
  bool loaded = false;
  bool loading = false;
  bool sending = false;
  String? error;

  /// 手上這一頁之前還有更早的事件（時間線頂端顯示「加载更早的动态」）。
  bool hasOlder = false;
  bool loadingOlder = false;

  int _lastSeq = 0;
  var _disposed = false;

  /// 讀取中又要讀（收到推送、剛做完操作）：讀完之後接著再讀一次，等著的一方等那一次讀完。
  Completer<void>? _again;
  var _againFull = false;

  /// 讀取中收到的推送說時間線已到哪個序號、開著的批次有沒有變。
  var _wantedSeq = 0;
  var _batchesMoved = false;

  String get _path => '/teams/${Uri.encodeComponent(teamId)}';

  void _spaceChanged() {
    if (_disposed) return;
    final latest = space.teams.where((item) => item.id == teamId).firstOrNull;
    if (latest == null) return;
    // ServerSpace 每次通知都會到這裡（會話、專案變動時也是）：這個團隊的摘要沒變、或比手上的舊時不重建。
    var batchesMoved = false;
    if (teamSummaryNewer(latest, summary)) {
      final previous = summary;
      // 開著的批次（編號或狀態）跟上一份摘要不同：批次改成已合入、已取消時後端只升修訂號、不寫團隊事件，摘要也不再帶
      // 它，不重讀詳情的話右側欄會照詳情裡的舊狀態一直把它放在「本批」。
      batchesMoved = previous != null && _detailBatches != null && !_sameOpenBatches(previous, latest);
      summary = latest;
      _reconcileLocalPendingReviews(latest);
      _syncLeaderTermDetail(latest);
      notifyListeners();
      _reloadSilentVerify(previous, latest);
    }
    // 「团队规则」頁開著時（側欄團隊選單開的控制器不自動讀取）也跟著推送重讀：其他視窗改了規則，這一頁要看到最新的，
    // 保存時才不會以舊稿蓋掉。
    if ((_autoLoad || _rulesWatchers > 0) && (latest.lastSeq > _lastSeq || batchesMoved)) {
      if (loading) {
        // 正在讀的那一次多半就會讀到這筆變動：讀完再看還缺不缺，不必一律再讀一次。
        _wantedSeq = math.max(_wantedSeq, latest.lastSeq);
        _batchesMoved = _batchesMoved || batchesMoved;
      } else {
        unawaited(refresh(incremental: true));
      }
    }
  }

  /// 兩份摘要開著的批次是否相同（只比編號與狀態：改標題、更新時間不必重讀詳情）。
  static bool _sameOpenBatches(TeamSummary a, TeamSummary b) {
    Set<String> keys(TeamSummary summary) => {for (final batch in summary.batches) '${batch.id}:${batch.status}'};
    final before = keys(a);
    final after = keys(b);
    return before.length == after.length && before.containsAll(after);
  }

  /// 讀團隊詳情：`incremental` 時只讀手上最後一筆之後的事件，否則讀最新的一頁。讀取中再呼叫時不略過：讀完之後接著
  /// 再讀一次（有一次要全部重讀就全部重讀）。
  Future<void> refresh({bool incremental = false}) {
    if (_disposed) return Future.value();
    if (loading) {
      _againFull = _againFull || !incremental;
      return (_again ??= Completer<void>()).future;
    }
    return _run(incremental: incremental);
  }

  Future<void> _run({required bool incremental}) async {
    loading = true;
    notifyListeners();
    try {
      if (incremental && loaded) {
        await _readNewer();
      } else {
        await _readLatest();
      }
      if (!_disposed) {
        error = null;
        loaded = true;
      }
    } on ApiError catch (failure) {
      if (!_disposed) error = failure.message;
    } catch (failure) {
      if (!_disposed) error = teamFailure(failure, '读取团队');
    } finally {
      loading = false;
      if (!_disposed) notifyListeners();
    }
    final again = _again;
    final behind = _wantedSeq > _lastSeq || _batchesMoved;
    _again = null;
    _wantedSeq = 0;
    _batchesMoved = false;
    if (again == null && !behind) return;
    final full = _againFull;
    _againFull = false;
    if (!_disposed) await _run(incremental: !full);
    again?.complete();
  }

  /// 讀一次詳情，請求只給常用的資料，並帶上手上任務的版本標記，後端只回不同的任務。
  Future<({TeamDetail detail, Map<String, dynamic> body})?> _readDetail({int? afterSeq}) async {
    Future<({TeamDetail detail, Map<String, dynamic> body})> read(String? rev) async {
      final query = [
        if (afterSeq != null) 'afterSeq=$afterSeq',
        'slim=1',
        if (rev != null && rev.isNotEmpty) 'tasksRev=${Uri.encodeQueryComponent(rev)}',
      ].join('&');
      final body = await space.api.get<Map<String, dynamic>>('$_path?$query');
      return (detail: TeamDetail.fromJson(body, server: space.group), body: body);
    }

    var got = await read(_slim?.rev);
    if (_disposed) return null;
    if (!_takeTasks(got.detail)) {
      // 清單裡有手上沒有的任務：這一份對不上，不帶標記重讀一次全部未結束的任務。
      got = await read(null);
      if (_disposed) return null;
      _takeTasks(got.detail);
    }
    _readRules(got.body);
    return got;
  }

  /// 換上讀到的任務；清單裡有手上缺的任務時不動，傳回 false。
  bool _takeTasks(TeamDetail detail) {
    final slim = detail.slim;
    if (slim == null) {
      _slim = null;
      _open.clear();
      _ended.clear();
      tasks = detail.tasks;
      _detailBatches = detail.summary.batches;
      return true;
    }
    final sent = {for (final task in detail.tasks) task.id: task};
    final next = <String, TeamTask>{};
    for (final id in slim.ids) {
      final task = sent[id] ?? (slim.delta ? _open[id] : null);
      if (task == null) return false;
      next[id] = task;
    }
    final first = _slim == null;
    final left = {
      for (final MapEntry(:key, :value) in _open.entries)
        if (!next.containsKey(key)) key: value,
    };
    var changed = first || sent.isNotEmpty || left.isNotEmpty;
    for (final ref in slim.refs) {
      changed = _rememberEnded(ref, known: left.remove(ref.id)) || changed;
    }
    for (final id in next.keys) {
      changed = _ended.remove(id) != null || changed;
    }
    _slim = slim;
    _open
      ..clear()
      ..addAll(next);
    _takeBatches(detail.summary.batches);
    if (changed) _collectTasks();
    // 移出清單卻沒有附上對照（清單太長、改用整體標記時）：逐項補讀，畫面不會當它不存在。
    for (final id in left.keys) {
      unawaited(loadTask(id).then((_) {}, onError: (_) {}));
    }
    return true;
  }

  /// 開著的批次換成 [open]，接上隨分頁讀到的已結束批次。
  void _takeBatches(List<TeamBatch> open) {
    _detailBatches = [
      for (final batch in _endedBatches.values)
        if (!open.any((item) => item.id == batch.id)) batch,
      ...open,
    ];
  }

  /// 記下一項已結束的任務；內容沒變時傳回 false。[known] 是它結束前手上的那一份。
  bool _rememberEnded(TeamTask ref, {TeamTask? known}) {
    final before = _ended[ref.id] ?? known;
    if (before != null && known == null && before.matches(ref)) return false;
    _ended[ref.id] = before == null ? ref : before.updatedBy(ref);
    return true;
  }

  void _collectTasks() {
    tasks = [..._open.values, ..._ended.values]..sort(compareTeamTasks);
  }

  /// 讀單一任務（`GET /teams/{id}/tasks/{task}`）；已結束的記在手上。
  Future<TeamTask?> loadTask(String taskId) async {
    final body = await space.api.get<Map<String, dynamic>>('$_path/tasks/${Uri.encodeComponent(taskId)}');
    if (body['task'] is! Map) return null;
    final task = TeamTask.fromJson((body['task'] as Map).cast<String, dynamic>());
    if (!_disposed && _slim != null && task.ended && !_open.containsKey(task.id)) {
      _ended[task.id] = task;
      _collectTasks();
      notifyListeners();
    }
    return task;
  }

  /// 讀一頁已結束的任務（由新到舊），讀到的記在手上，點擊後照編號找得到。[query] 是篩選條件（`status`、`batch`、
  /// `requirement`、`q`、`openBatches`），[before] 是上一頁給的位置。
  Future<TeamTaskPage> loadEndedTasks(Map<String, String> query, {String? before, int? limit}) async {
    final params = Uri(queryParameters: {...query, 'before': ?before, 'limit': ?limit?.toString()}).query;
    final body = await space.api.get<Map<String, dynamic>>('$_path/tasks?$params');
    final page = TeamTaskPage.fromJson(body);
    if (_disposed || _slim == null) return page;
    for (final task in page.tasks) {
      if (!_open.containsKey(task.id)) _ended[task.id] = task;
    }
    for (final batch in page.batches) {
      if (!batch.open) _endedBatches[batch.id] = batch;
    }
    _takeBatches([
      for (final batch in _detailBatches ?? const <TeamBatch>[])
        if (batch.open) batch,
    ]);
    _collectTasks();
    notifyListeners();
    return page;
  }

  /// 成員目前的角色說明全文；沒有設定時是空字串。舊的執行內核沒有 `GET /teams/{id}/members/{sid}`，全文已在摘要裡。
  Future<String> loadRolePrompt(String sessionId) async {
    if (!pagedHistory) {
      final member = summary?.memberBySession(sessionId);
      if (member != null && !member.rolePromptOmitted) return member.rolePrompt ?? '';
    }
    final body = await space.api.get<Map<String, dynamic>>('$_path/members/${Uri.encodeComponent(sessionId)}');
    // 沒有這一欄就不是角色說明：照讀取失敗處理，不可當成空白而讓保存蓋掉原本的內容。
    if (!body.containsKey('rolePrompt')) throw const FormatException('缺少 rolePrompt');
    final text = body['rolePrompt'];
    return text is String ? text : '';
  }

  Future<void> _readLatest() async {
    final got = await _readDetail();
    if (got == null) return;
    final detail = got.detail;
    events = applyApprovalResolutions(detail.events);
    hasOlder = detail.hasOlder;
    // 精簡詳情先讀事件再讀摘要：沒有事件時摘要的序號可能是之後才寫的，照 0 才不會漏讀。
    _lastSeq = events.isEmpty ? (detail.slim == null ? detail.summary.lastSeq : 0) : events.last.seq;
    // 全量重新載入時以伺服器最新摘要與時間線為準，清除先前殘留的本頁暫存基準。
    _localPendingReviews.clear();
    _reconcileWatchdogErrors();
    _adopt(detail.summary);
  }

  Future<void> _readNewer() async {
    // 一頁一頁讀到最後：拿滿一頁（後端說還有，或舊的後端剛好給滿一頁）就從這一頁最後一筆接著讀。
    for (var page = 0; page < 100; page++) {
      final got = await _readDetail(afterSeq: _lastSeq);
      if (got == null) return;
      final detail = got.detail;
      events = mergeTeamEvents(events, detail.events);
      if (detail.events.isNotEmpty) _lastSeq = math.max(_lastSeq, detail.events.last.seq);
      _reconcileWatchdogErrors();
      _adopt(detail.summary);
      // 驗證的工作有變（排隊、開始、結束各寫一則時間線）：讀過「验证」分頁的，或統籌頁的團隊工作膠囊要看驗證清單的
      // （[watchVerify]，上一次讀失敗時也靠這裡重試），跟著重讀。
      if ((verify != null || watchVerify) && detail.events.any((event) => event.kind == 'verify')) {
        unawaited(loadVerify());
      }
      // 統籌休假事件到達時，若已讀過該任期詳情且尚未在重讀中則同步刷新。
      final termId = summary?.leaderVacation?.id;
      if (termId != null &&
          termId.isNotEmpty &&
          leaderTermDetail?.termId == termId &&
          !loadingLeaderTerm &&
          detail.events.any((event) => event.isLeaderLeaveEvent)) {
        unawaited(loadLeaderLeaveTerm(termId).then((_) {}, onError: (_) {}));
      }
      final full = detail.hasMore || detail.events.length >= teamEventPage;
      if (!full || detail.events.isEmpty) break;
    }
  }

  /// 讀到的摘要比手上的新才換上並寫回 ServerSpace：讀取中收到的推送比這次讀到的新時，不被它蓋掉。
  void _adopt(TeamSummary next) {
    if (!teamSummaryNewer(next, summary)) return;
    final previous = summary;
    summary = next;
    _reconcileLocalPendingReviews(next);
    _syncLeaderTermDetail(next);
    final listed = space.teams.where((item) => item.id == teamId).firstOrNull;
    if (teamSummaryNewer(next, listed)) space.putTeam(next);
    _reloadSilentVerify(previous, next);
  }

  void _reloadSilentVerify(TeamSummary? previous, TeamSummary next) {
    if (previous == null || previous.verifyRequestRevision == next.verifyRequestRevision) return;
    // 只有膠囊需要即時更新要求時刻；未在監看時記下缺口，進入整合階段再補讀。
    _silentVerifyStale = true;
    if (watchVerify) unawaited(loadVerify());
  }

  /// 往前翻一頁（時間線頂端的「加载更早的动态」）。
  Future<void> loadOlder() async {
    if (_disposed || loadingOlder || !hasOlder || events.isEmpty) return;
    loadingOlder = true;
    notifyListeners();
    try {
      final body = await space.api.get<Map<String, dynamic>>('$_path?beforeSeq=${events.first.seq}&eventsOnly=1');
      if (_disposed) return;
      final page = TeamEventPage.fromJson(body);
      if (_slim != null) {
        var changed = false;
        for (final ref in page.refs) {
          if (!_open.containsKey(ref.id)) changed = _rememberEnded(ref) || changed;
        }
        if (changed) _collectTasks();
      }
      events = mergeTeamEvents(events, page.events);
      hasOlder = page.hasOlder && page.events.isNotEmpty;
    } finally {
      loadingOlder = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 經團隊送訊息最多等這麼久。後端排進佇列之前要先拿到團隊的慢操作鎖（server/src/teams.rs 的 `send_message`；
  /// 分派、合併分支、喚醒成員、驗證取快照也拿這把鎖），再按需啟動或恢復收件人（`ensure_member_running`；收件人正在
  /// 結束或重新連接時另等最多 20 秒），用一般請求的 10 秒，後端還在處理時頁面就判成失敗。60 秒不是後端處理時間的上限：
  /// 超過時再對照時間線 15 秒，仍查不到就放回原文；要根治須由後端以請求 ID 去重。
  static const sendWait = Duration(seconds: 60);

  /// 這一頁送出（或對照確認）過的使用者訊息最大的序號：背景刷新還沒讀到時，下一次對照不把它當成新的那一則。
  int _sentSeq = 0;

  /// 直接讀 [afterSeq] 之後的時間線（不經 [refresh]，頁面關閉後也能確認），找這次送出的使用者訊息。
  Future<({int seq, String targetName, bool queued})?> _findSent(String text, int afterSeq) async {
    final found = <TeamEvent>[];
    var after = afterSeq;
    for (var page = 0; page < 20; page++) {
      final body = await space.api.get<Map<String, dynamic>>('$_path?afterSeq=$after&eventsOnly=1');
      final got = TeamEventPage.fromJson(body);
      found.addAll(got.events.where((event) => event.seq > after));
      // 拿滿一頁（後端說還有，或舊的後端剛好給滿一頁）就從這一頁最後一筆接著讀，跟 [_readNewer] 一樣。
      final full = got.hasMore || got.events.length >= teamEventPage;
      if (got.events.isEmpty || !full) break;
      after = math.max(after, got.events.last.seq);
    }
    return teamMessageLanded(found, afterSeq, text);
  }

  Future<({String targetName, bool queued})> sendMessage(
    String text, {
    String? targetSessionId,
    String? page,
    String? ownerKey,
  }) async {
    sending = true;
    error = null;
    notifyListeners();
    // 送出前時間線讀到的最後一筆：結果未知時只找這之後的 `user_msg`。
    final before = math.max(math.max(_lastSeq, summary?.lastSeq ?? 0), _sentSeq);
    try {
      final Object? raw;
      try {
        raw = await space.api.post<Object?>('$_path/messages', {
          'text': text,
          'targetSessionId': ?targetSessionId,
          'page': ?page,
          'ownerKey': ?ownerKey,
        }, sendWait);
      } on ApiError catch (failure) {
        // 後端回了錯誤，或連線層確定沒送出（指紋不符、要登入…）：照失敗處理。
        if (failure.status != 0 || !failure.transient) rethrow;
        // 逾時或連線中斷：請求可能已到後端並排進佇列。時間線出現這則訊息就算已送出（不放回原文、不重送），
        // 到期仍沒有才照失敗處理。
        final landed = await confirmUnknownSend(() => _findSent(text, before));
        if (landed == null) rethrow;
        _sentSeq = math.max(_sentSeq, landed.seq);
        unawaited(refresh(incremental: true));
        return (targetName: landed.targetName, queued: landed.queued);
      }
      final body = raw is Map ? raw : const <Object?, Object?>{};
      if (body['event'] case {'seq': final int seq}) _sentSeq = math.max(_sentSeq, seq);
      // POST 成功即視為送出完成並立刻解鎖輸入卡，增量刷新改在背景執行（refresh 內部已捕捉所有例外）。
      unawaited(refresh(incremental: true));
      return (targetName: body['targetName'] as String? ?? '统筹', queued: body['queued'] == true);
    } finally {
      sending = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> addMember(TeamDraftMember draft, {Map<String, int> defaultContextWindows = const {}}) async {
    final body = await space.api.post<Map<String, dynamic>>(
      '$_path/members',
      draft.toJson(defaultContextWindows: defaultContextWindows),
    );
    final next = TeamSummary.fromJson(body, server: space.group);
    summary = next;
    space.putTeam(next);
    await refresh(incremental: true);
  }

  Future<void> removeMember(String sessionId) async {
    final body = await space.api.delete<Map<String, dynamic>>('$_path/members/${Uri.encodeComponent(sessionId)}');
    final next = TeamSummary.fromJson(body, server: space.group);
    summary = next;
    space.putTeam(next);
    await refresh(incremental: true);
  }

  /// 對一個任務做一件事（重试、转派、停止、不再处理）：同一個任務正在處理時不再送（傳回 false），處理中記在 [taskActions]。
  Future<bool> _taskAction(String taskId, String action, Future<void> Function() send) async {
    if (taskActions.containsKey(taskId)) return false;
    taskActions[taskId] = action;
    notifyListeners();
    try {
      await send();
      await refresh(incremental: true);
      return true;
    } finally {
      taskActions.remove(taskId);
      if (!_disposed) notifyListeners();
    }
  }

  Future<bool> retryTask(String taskId) => _taskAction(
    taskId,
    'retry',
    () => space.api.post<Map<String, dynamic>>('$_path/tasks/${Uri.encodeComponent(taskId)}/retry', const {}),
  );

  Future<bool> reassignTask(String taskId, String assigneeSessionId, {String? note}) => _taskAction(
    taskId,
    'reassign',
    () => space.api.post<Map<String, dynamic>>('$_path/tasks/${Uri.encodeComponent(taskId)}/reassign', {
      'assigneeSessionId': assigneeSessionId,
      if (note != null && note.isNotEmpty) 'note': note,
    }),
  );

  Future<bool> stopTask(String taskId) => _taskAction(
    taskId,
    'stop',
    () => space.api.post<Map<String, dynamic>>('$_path/tasks/${Uri.encodeComponent(taskId)}/stop', const {}),
  );

  /// 不再處理這個任務：已暫停、待開始、執行中、等你批准的都能取消，執行中與等你批准時後端先停下成員
  /// 這一輪；取消之後仍可重試。
  Future<bool> cancelTask(String taskId) => _taskAction(
    taskId,
    'cancel',
    () => space.api.post<Map<String, dynamic>>('$_path/tasks/${Uri.encodeComponent(taskId)}/cancel', const {}),
  );

  /// 執行看守寫入動作（`resend`、`remind`、`reassign`）：記錄 `watchdogErrors`，遇到 409／404 時自動刷新團隊詳情（不自動重送）。
  Future<Map<String, dynamic>?> _watchdogWrite({
    required String taskId,
    required String incidentId,
    required String action,
    required String subpath,
    required Map<String, Object?> payload,
  }) async {
    if (taskActions.containsKey(taskId)) return null;
    taskActions[taskId] = action;
    watchdogErrors.remove(incidentId);
    _watchdogErrorContext.remove(incidentId);
    notifyListeners();
    try {
      final body = await space.api.post<Map<String, dynamic>>(
        '$_path/tasks/${Uri.encodeComponent(taskId)}/watchdog/$subpath',
        payload,
      );
      await refresh(incremental: true);
      return body;
    } on ApiError catch (failure) {
      if (!_disposed) {
        if (failure.status == 409 || failure.status == 404) {
          await refresh(incremental: false);
        }
        if (!_disposed && apiErrorCode(failure) != 'confirmation_required') {
          _recordWatchdogError(incidentId, failure.message);
          notifyListeners();
        }
      }
      rethrow;
    } catch (failure) {
      if (!_disposed) {
        _recordWatchdogError(incidentId, teamFailure(failure, watchdogActionLabel(action)));
        notifyListeners();
      }
      rethrow;
    } finally {
      taskActions.remove(taskId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 看守動作：重新發送任務（`POST /teams/{id}/tasks/{taskId}/watchdog/resend`）。
  Future<Map<String, dynamic>?> watchdogResend({
    required String taskId,
    required String incidentId,
    required String attemptId,
    required bool confirmPossibleDuplicate,
    String? requestId,
  }) => _watchdogWrite(
    taskId: taskId,
    incidentId: incidentId,
    action: 'resend',
    subpath: 'resend',
    payload: {
      'incidentId': incidentId,
      'attemptId': attemptId,
      'requestId': requestId ?? nextWatchdogRequestId(),
      'confirmPossibleDuplicate': confirmPossibleDuplicate,
    },
  );

  /// 看守動作：提醒成員回報進度（`POST /teams/{id}/tasks/{taskId}/watchdog/remind`）。
  Future<Map<String, dynamic>?> watchdogRemind({
    required String taskId,
    required String incidentId,
    required String attemptId,
    String? requestId,
  }) => _watchdogWrite(
    taskId: taskId,
    incidentId: incidentId,
    action: 'remind',
    subpath: 'remind',
    payload: {'incidentId': incidentId, 'attemptId': attemptId, 'requestId': requestId ?? nextWatchdogRequestId()},
  );

  /// 看守動作：轉派任務給團隊其他成員（`POST /teams/{id}/tasks/{taskId}/watchdog/reassign`）。
  Future<Map<String, dynamic>?> watchdogReassign({
    required String taskId,
    required String incidentId,
    required String attemptId,
    required String assigneeSessionId,
    String? note,
    String? requestId,
  }) {
    final trimmed = note?.trim();
    return _watchdogWrite(
      taskId: taskId,
      incidentId: incidentId,
      action: 'reassign',
      subpath: 'reassign',
      payload: {
        'incidentId': incidentId,
        'attemptId': attemptId,
        'requestId': requestId ?? nextWatchdogRequestId(),
        'assigneeSessionId': assigneeSessionId,
        if (trimmed != null && trimmed.isNotEmpty) 'note': trimmed,
      },
    );
  }

  /// 看守動作：讀取該次任務已投影的最後回覆（`GET /teams/{id}/tasks/{taskId}/watchdog/last-reply`）。
  Future<TeamWatchdogLastReply?> watchdogLastReply({
    required String taskId,
    required String incidentId,
    required String attemptId,
  }) async {
    if (loadingLastReplies.contains(incidentId)) return null;
    loadingLastReplies.add(incidentId);
    watchdogErrors.remove(incidentId);
    _watchdogErrorContext.remove(incidentId);
    notifyListeners();
    try {
      final path =
          '$_path/tasks/${Uri.encodeComponent(taskId)}/watchdog/last-reply'
          '?incidentId=${Uri.encodeQueryComponent(incidentId)}'
          '&attemptId=${Uri.encodeQueryComponent(attemptId)}';
      final body = await space.api.get<Map<String, dynamic>>(path);
      return TeamWatchdogLastReply.fromJson(body);
    } on ApiError catch (failure) {
      if (!_disposed) {
        if (failure.status == 409 || failure.status == 404) {
          await refresh(incremental: false);
        }
        if (!_disposed) {
          _recordWatchdogError(incidentId, failure.message);
          notifyListeners();
        }
      }
      rethrow;
    } catch (failure) {
      if (!_disposed) {
        _recordWatchdogError(incidentId, teamFailure(failure, '查看最后回复'));
        notifyListeners();
      }
      rethrow;
    } finally {
      loadingLastReplies.remove(incidentId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 停下成員這一輪（按 CLI 的中斷鍵；後端只在 CLI 正在工作或等你時送）：拒絕之後停不下來的 CLI（適配器的
  /// `stopAfterDeny`）用，跟會話頁的 `_stopTurn` 一樣先等 250 毫秒。傳回後端有沒有送。
  Future<bool> interruptMember(String sessionId) async {
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final body = await space.api.post<Map<String, dynamic>>(
      '$_path/members/${Uri.encodeComponent(sessionId)}/interrupt',
      const {},
    );
    return body['sent'] == true;
  }

  Future<String> wakeMember(String sessionId) async {
    if (wakingMembers.contains(sessionId)) return sessionId;
    wakingMembers.add(sessionId);
    notifyListeners();
    try {
      final body = await space.api.post<Map<String, dynamic>>(
        '$_path/members/${Uri.encodeComponent(sessionId)}/wake',
        const {},
      );
      final realId = body['sessionId'] as String? ?? sessionId;
      if (body['summary'] is Map) {
        _adopt(TeamSummary.fromJson((body['summary'] as Map).cast<String, dynamic>(), server: space.group));
      }
      await refresh(incremental: true);
      return realId;
    } finally {
      wakingMembers.remove(sessionId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 保存團隊設定；正在保存時不再送（傳回 false）。[watchdogProfile] 只在後端支援 `teamWatchdog` 時傳入。
  Future<bool> updateSettings({
    String? name,
    bool? autoWorktree,
    int? idleSleepMinutes,
    bool? notifyLeader,
    String? watchdogProfile,
  }) async {
    if (saving) return false;
    saving = true;
    notifyListeners();
    try {
      final body = await space.api.patch<Map<String, dynamic>>(_path, {
        'name': ?name,
        'autoWorktree': ?autoWorktree,
        'idleSleepMinutes': ?idleSleepMinutes,
        'notifyLeader': ?notifyLeader,
        'watchdogProfile': ?watchdogProfile,
      });
      // 回應是更新後的團隊摘要：一併帶著規則（沒有這個功能的執行內核不帶，不動手上的）。
      _readRules(body);
      final next = TeamSummary.fromJson(body, server: space.group);
      summary = next;
      space.putTeam(next);
      return true;
    } finally {
      saving = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 團隊規則（「团队规则」頁）：讀到團隊之前 [rulesKnown] 是 false；讀到了而 [rules]
  /// 是 null 代表執行內核還沒有這個功能（入口寫「当前执行内核不支持」）。
  TeamRulesState? rules;
  bool rulesKnown = false;
  bool rulesSaving = false;

  /// 上一次保存失敗的原因（不含「保存失败：」）；成功或重新保存時清掉。
  String? rulesError;

  /// 上一次保存成功的時刻（毫秒）：狀態列照它寫「已保存」。
  int? rulesSavedAt;

  /// 保存途中又改了：存完接著存最新的一份（只留最後一份，不一筆一筆排隊）。
  TeamRules? _rulesPending;

  /// 正在送出的那一份。
  TeamRules? _rulesSending;

  /// 頁面上還有沒存完的更改（正在保存或排著要存）。
  bool get rulesBusy => rulesSaving || _rulesPending != null;

  /// 下一次修改的底稿：排著要存的、正在送出的，都沒有時是執行內核最新的一份（舊團隊是 null，由頁面照預設）。
  /// 頁面每次只把自己改到的欄位套在它上面，不送整份舊稿。
  TeamRules? get rulesLatest => _rulesPending ?? _rulesSending ?? rules?.shown;

  /// 開著「团队规则」頁的數量：大於 0 時收到推送就重讀（見 [_spaceChanged]）。
  var _rulesWatchers = 0;

  void watchRules() => _rulesWatchers++;
  void unwatchRules() => _rulesWatchers = math.max(0, _rulesWatchers - 1);

  /// 團隊詳情的 JSON 是攤平的摘要（後端 `TeamDetail` 的 `#[serde(flatten)]`）：規則的鍵就在最上層。比手上舊的
  /// （`rulesVersion` 較小：保存前就送出、保存後才回來的讀取）不採用。
  void _readRules(Map<String, dynamic> team) {
    final next = teamRulesOf(team);
    final current = rules;
    if (next != null && current != null && next.version < current.version) {
      rulesKnown = true;
      return;
    }
    rules = next;
    rulesKnown = true;
  }

  /// 保存團隊規則（整份取代；後端驗證後寫入、版本加一，時間線記一筆）。正在保存時記下這一份，存完接著存。
  Future<void> saveRules(TeamRules next) async {
    if (_disposed) return;
    if (rulesSaving) {
      _rulesPending = next;
      notifyListeners();
      return;
    }
    rulesSaving = true;
    _rulesSending = next;
    rulesError = null;
    notifyListeners();
    try {
      final body = await space.api.patch<Map<String, dynamic>>(_path, {'rules': next.raw});
      if (_disposed) return;
      rules = teamRulesOf(body) ?? TeamRulesState(stored: next, effective: next, version: (rules?.version ?? 0) + 1);
      rulesKnown = true;
      rulesSavedAt = clock.now().millisecondsSinceEpoch;
      final updated = TeamSummary.fromJson(body, server: space.group);
      summary = updated;
      space.putTeam(updated);
    } catch (failure) {
      rulesError = failure is ApiError && failure.message.isNotEmpty ? failure.message : '请稍后重试';
    } finally {
      rulesSaving = false;
      _rulesSending = null;
      final pending = _rulesPending;
      _rulesPending = null;
      if (!_disposed) {
        notifyListeners();
        if (pending != null) unawaited(saveRules(pending));
      }
    }
  }

  /// 歸檔團隊，傳回結束會話、清理 worktree 的結果（後端沒給時是空的）；正在歸檔時不再送（傳回 null）。
  Future<TeamArchiveReport?> archive({bool terminateSessions = false, bool cleanupMergedWorktrees = false}) async {
    if (archiving) return null;
    archiving = true;
    notifyListeners();
    try {
      final body = await space.api.patch<Map<String, dynamic>>(_path, {
        'archived': true,
        'terminateSessions': terminateSessions,
        'cleanupMergedWorktrees': cleanupMergedWorktrees,
      });
      space.removeTeam(teamId);
      return switch (body['archive']) {
        final Map<dynamic, dynamic> report => TeamArchiveReport.fromJson(report.cast<String, dynamic>()),
        _ => const TeamArchiveReport(),
      };
    } finally {
      archiving = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 把審批卡標成已處理（這台剛按下，或後端回覆已處理過）。
  void _markResolved(String approvalId, String? decision, String? message) {
    events = [
      for (final ev in events)
        if (ev.kind == 'approval' && ev.approvalId == approvalId && !ev.approvalResolved)
          ev.withPayload({
            ...ev.payload,
            'resolved': true,
            'decision': ?decision,
            if (message != null && message.isNotEmpty) 'decisionMessage': message,
          })
        else
          ev,
    ];
  }

  /// 在團隊群聊時間線內就地回應成員會話的請求：把決定交給等著的 hook（允许、本会话都允许、拒绝、拒绝并说明、提問的答案、
  /// 交回終端）。走哪一條路由團隊頁照 logic/approval_flow.dart 的 `approvalPlan` 決定；[stopAfter] 時交回之後停下成員這一輪
  /// （[interruptMember]，停不下時丟錯，卡片照樣標成已處理；交回成功時先呼叫 [onHandedOver]）。[busy] 是轉圈的那一顆（見
  /// [decidingApprovals]），沒給時照決定的名稱。
  /// 正在送同一張卡時不再送（傳回 false）。
  Future<bool> decideApproval({
    required String sessionId,
    required String approvalId,
    required Decision decision,
    String? message,
    Map<String, Object>? answers,
    int? option,
    bool persist = false,
    bool screen = false,
    ({String? page, String? ownerKey})? control,
    String? busy,
    bool stopAfter = false,
    VoidCallback? onHandedOver,
  }) async {
    if (decidingApprovals.containsKey(approvalId)) return false;
    decidingApprovals[approvalId] = busy ?? decision.name;
    notifyListeners();
    var keepBusy = false;
    try {
      final trimmed = message?.trim();
      try {
        // 終端畫面審批（agy）由後端核對畫面後替你按鍵：帶統籌頁的輸入權（[control]，跟團隊發送接口一樣）。
        await space.api.post<Map<String, dynamic>>(
          '/sessions/${Uri.encodeComponent(sessionId)}/approvals/${Uri.encodeComponent(approvalId)}',
          approvalBody(
            decision: decision,
            message: trimmed != null && trimmed.isNotEmpty ? trimmed : null,
            answers: answers,
            option: option,
            persist: persist,
            screen: screen,
            control: control,
          ),
        );
      } on ApiError catch (failure) {
        switch (approvalFailure(failure).kind) {
          // 已處理過（其他裝置已決定、已在終端中選擇）或會話已不在：卡片標成已處理，不再提供按鈕；結果由增量讀取補上。
          case ApprovalFailureKind.handled:
            _markResolved(approvalId, null, null);
            _recordAnsweredWait(sessionId, approvalId: approvalId);
            if (!_disposed) notifyListeners();
            unawaited(refresh(incremental: true));
          case _ when failure.status == 404:
            _markResolved(approvalId, null, null);
            _recordAnsweredWait(sessionId, approvalId: approvalId);
            if (!_disposed) notifyListeners();
            unawaited(refresh(incremental: true));
          // 已經有一次在處理：卡片保持處理中、不再送，等收場的那一筆（最多 15 秒）。
          case ApprovalFailureKind.inProgress:
            keepBusy = true;
            Timer(const Duration(seconds: 15), () {
              if (_disposed || decidingApprovals.remove(approvalId) == null) return;
              notifyListeners();
            });
          // 終端的提示變了（沒有按任何鍵）、無法確認：不標成已處理，照後端的時間線換成新的卡片或收場的結果。
          case ApprovalFailureKind.changed || ApprovalFailureKind.terminal:
            unawaited(refresh(incremental: true));
          default:
            break;
        }
        rethrow;
      }
      // 樂觀標記該審批事件已處理並記錄答後寬限，隨後以增量讀取同步最新任務與狀態；若來自成員會話快照亦一併重讀會話清單。
      final inTimeline = events.any((ev) => ev.kind == 'approval' && ev.approvalId == approvalId);
      _markResolved(approvalId, decision.name, trimmed);
      _recordAnsweredWait(sessionId, approvalId: approvalId);
      if (!_disposed) notifyListeners();
      onHandedOver?.call();
      if (stopAfter) await interruptMember(sessionId);
      if (!inTimeline) unawaited(space.refresh().catchError((_) {}));
      await refresh(incremental: true);
      return true;
    } finally {
      if (!keepBusy) decidingApprovals.remove(approvalId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 在統籌頁直接回應成員的啟動信任提示（`trust` 對應 `/trust`，`hooks` 對應 `/trust-hooks`）。
  /// 帶上統籌串流的輸入權憑證（[control]），使成員會話由他台握著或保留時，後端可改依統籌會話輸入權核對放行。
  /// 送出成功後立即記錄 [answeredMemberWaits]（[answeredGrace] 寬限），避免在會話快照更新前可重複點擊或閃出終端等待。
  Future<bool> trustMemberStartup(
    String sessionId,
    String startup, {
    ({String? page, String? ownerKey})? control,
  }) async {
    if (_disposed || trustingMembers.contains(sessionId)) return false;
    trustingMembers.add(sessionId);
    notifyListeners();
    try {
      final action = startup == 'hooks' ? 'trust-hooks' : 'trust';
      final body = <String, Object?>{
        if (control?.page != null && control!.page!.isNotEmpty) 'page': control.page,
        if (control?.ownerKey != null && control!.ownerKey!.isNotEmpty) 'ownerKey': control.ownerKey,
      };
      await space.api.post<Object?>('/sessions/${Uri.encodeComponent(sessionId)}/$action', body.isEmpty ? null : body);
      if (_disposed) return true;
      _recordAnsweredWait(sessionId);
      unawaited(space.refresh().catchError((_) {}));
      unawaited(refresh(incremental: true));
      return true;
    } finally {
      trustingMembers.remove(sessionId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 拉取團隊所有 worktree 分支改動與檔案重疊衝突預檢結果。
  Future<void> loadChanges() async {
    if (_disposed || loadingChanges) return;
    loadingChanges = true;
    notifyListeners();
    try {
      final body = await space.api.get<Map<String, dynamic>>('$_path/changes');
      if (_disposed) return;
      changes = TeamChangesReport.fromJson(body);
      changesError = null;
    } catch (failure) {
      // 讀不到時另外標出原因，不寫成「没有 worktree 分支」；上一次讀到的照舊留著。
      if (!_disposed) changesError = teamFailure(failure, '读取分支改动');
    } finally {
      loadingChanges = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 「验证」分頁：驗證項目與最近的工作（讀過一次之後，時間線有驗證事件時跟著重讀）。
  TeamVerifyReport? verify;
  bool loadingVerify = false;

  /// 讀取「验证」失敗的原因（讀到了是 null）。
  String? verifyError;

  /// 正在送出的驗證要求：項目名稱（同一項一次只送一個）。
  final Set<String> verifyRequests = <String>{};

  /// 正在保存角色說明的成員會話。
  final Set<String> savingRolePrompts = <String>{};

  /// 正在更新休假狀態的成員會話（防連點）。
  final Set<String> savingVacations = <String>{};

  /// 設定成員開始休假或修改回歸時間（[until] 為 UTC 毫秒，null 表示手動銷假）：後端回更新後的摘要。
  Future<void> setMemberVacation(String sessionId, {int? until}) async {
    if (savingVacations.contains(sessionId)) return;
    savingVacations.add(sessionId);
    notifyListeners();
    try {
      final body = await space.api.post<Map<String, dynamic>>(
        '$_path/members/${Uri.encodeComponent(sessionId)}/vacation',
        <String, Object?>{'until': until},
      );
      if (_disposed) return;
      final next = TeamSummary.fromJson(body, server: space.group);
      summary = next;
      space.putTeam(next);
      await refresh(incremental: true);
    } finally {
      savingVacations.remove(sessionId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 手動銷假：後端回更新後的摘要。
  Future<void> endMemberVacation(String sessionId) async {
    if (savingVacations.contains(sessionId)) return;
    savingVacations.add(sessionId);
    notifyListeners();
    try {
      final body = await space.api.delete<Map<String, dynamic>>(
        '$_path/members/${Uri.encodeComponent(sessionId)}/vacation',
      );
      if (_disposed) return;
      final next = TeamSummary.fromJson(body, server: space.group);
      summary = next;
      space.putTeam(next);
      await refresh(incremental: true);
    } finally {
      savingVacations.remove(sessionId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 正在送出的評價請求鍵（`'__all__'` 或單一成員會話 ID，防止連點）。
  final Set<String> reviewRequests = <String>{};

  /// 正在送出的成員單獨評價統籌請求鍵（`reviewerSessionId->targetSessionId`，防止連點）。
  final Set<String> leaderReviewRequests = <String>{};

  /// 正在送出的反思訪談請求鍵（`targetSessionId`，防止連點）。
  final Set<String> interviewRequests = <String>{};

  /// 本頁剛送出評價請求時記下的暫存基準（評價到達、後端確認結案、逾時或全量重載後自動清除）。
  final Map<String, ({int baseCount, int recordedAt, int minRevision})> _localPendingReviews = {};

  /// 從目前工作區會話清單建立舊會話 ID → 接替新會話 ID 的映射，供跨重新連線／恢復歸併同一位成員。
  Map<String, String> _sessionReplacements() {
    final latestAt = <String, int>{};
    final map = <String, String>{};
    for (final session in space.sessions) {
      final replaces = session.replaces;
      if (replaces == null || replaces.isEmpty || replaces == session.id) continue;
      final prevAt = latestAt[replaces];
      if (prevAt == null || session.createdAt >= prevAt) {
        latestAt[replaces] = session.createdAt;
        map[replaces] = session.id;
      }
    }
    return map;
  }

  /// 對帳並清理本頁暫存的待評價基準：會話更替時遷移鍵，評價次數增加、後端明確回報無待處理請求或逾時即清除。
  void _reconcileLocalPendingReviews(TeamSummary? next) {
    if (next == null || _localPendingReviews.isEmpty) return;
    final replacements = _sessionReplacements();
    final bySid = <String, TeamMember>{
      for (final m in next.members)
        if (!m.isLeadershipSeat && m.sessionId.isNotEmpty) m.sessionId: m,
    };
    final nowMs = clock.now().millisecondsSinceEpoch;
    final updated = <String, ({int baseCount, int recordedAt, int minRevision})>{};
    _localPendingReviews.forEach((rawSid, entry) {
      var sid = rawSid;
      for (var hop = 0; hop < 32 && !bySid.containsKey(sid); hop++) {
        final nextSid = replacements[sid];
        if (nextSid == null || nextSid.isEmpty || nextSid == sid) break;
        sid = nextSid;
      }
      final member = bySid[sid];
      if (member == null) return;
      if (member.reviewCount > entry.baseCount) return;
      if (nowMs > entry.recordedAt && nowMs - entry.recordedAt > pendingReviewMaxAgeMs) return;
      if (member.hasPendingReviewField &&
          !member.pendingReview &&
          (next.revision == 0 || next.revision > entry.minRevision)) {
        return;
      }
      final prev = updated[sid];
      if (prev == null || entry.recordedAt >= prev.recordedAt) {
        updated[sid] = entry;
      }
    });
    _localPendingReviews
      ..clear()
      ..addAll(updated);
  }

  /// 目前仍在等待統籌評價的成員會話 ID 集合（照後端權威狀態、時間線事件、會話接替與本頁暫存基準計算）。
  Set<String> get pendingReviewSessionIds {
    _reconcileLocalPendingReviews(summary);
    return pendingReviewMembers(
      events,
      summary?.members ?? const [],
      localPendingBaseCount: {for (final entry in _localPendingReviews.entries) entry.key: entry.value.baseCount},
      sessionReplacements: _sessionReplacements(),
    );
  }

  /// 請求統籌評價成員（[memberIds] 為 null 時評價統籌以外的全部成員）。
  Future<TeamReviewRequestResult?> requestReviews({List<String>? memberIds}) async {
    final key = memberIds == null ? '__all__' : memberIds.join(',');
    if (reviewRequests.contains(key)) return null;
    reviewRequests.add(key);
    notifyListeners();
    try {
      final beforeRev = summary?.revision ?? 0;
      final body = await space.api.post<Map<String, dynamic>>(
        '$_path/reviews/request',
        memberIds == null ? const <String, Object?>{} : <String, Object?>{'members': memberIds},
      );
      if (_disposed) return null;
      final result = TeamReviewRequestResult.fromJson(body);
      final recordedAt = clock.now().millisecondsSinceEpoch;
      for (final sid in [...result.requestedMembers, ...result.pendingMembers]) {
        _localPendingReviews[sid] = (
          baseCount: summary?.memberBySession(sid)?.reviewCount ?? 0,
          recordedAt: recordedAt,
          minRevision: beforeRev,
        );
      }
      await refresh(incremental: true);
      return result;
    } finally {
      reviewRequests.remove(key);
      if (!_disposed) notifyListeners();
    }
  }

  /// 讀取單一角色的歷次評價與反思訪談紀錄（由新到舊，打開詳情時讀一次、不輪詢）。
  Future<TeamMemberReviewHistory> loadMemberReviewHistory(String sessionId) async {
    final body = await space.api.get<Map<String, dynamic>>(
      '$_path/reviews?member=${Uri.encodeQueryComponent(sessionId)}',
    );
    return TeamMemberReviewHistory.fromJson(body);
  }

  /// 讀取單一成員的歷次評價（由新到舊，向下相容既有呼叫點）。
  Future<List<TeamMemberReview>> loadMemberReviews(String sessionId) async =>
      (await loadMemberReviewHistory(sessionId)).reviews;

  /// 由指定普通成員單獨評價原統籌或臨時統籌（`POST /teams/{id}/reviews/request-leader`，嚴格對齊 `deny_unknown_fields`）。
  Future<TeamLeaderReviewRequestResult?> requestLeaderReview({
    required String reviewerSessionId,
    required String targetSessionId,
    String? termId,
  }) async {
    final key = '$reviewerSessionId->$targetSessionId:${termId ?? ''}';
    if (leaderReviewRequests.contains(key)) return null;
    leaderReviewRequests.add(key);
    notifyListeners();
    try {
      final body = await space.api.post<Map<String, dynamic>>('$_path/reviews/request-leader', <String, Object?>{
        'reviewerSessionId': reviewerSessionId,
        'targetSessionId': targetSessionId,
        if (termId != null && termId.isNotEmpty) 'termId': termId,
      }, sendWait);
      if (_disposed) return null;
      final result = TeamLeaderReviewRequestResult.fromJson(body);
      await refresh(incremental: true);
      return result;
    } finally {
      leaderReviewRequests.remove(key);
      if (!_disposed) notifyListeners();
    }
  }

  /// 對指定角色（普通成員、原統籌或臨時統籌）發起評價後的反思訪談（`POST /teams/{id}/reviews/interview`，嚴格對齊 `deny_unknown_fields`）。
  Future<TeamReviewInterview?> requestReviewInterview({
    required String targetSessionId,
    required List<String> reviewIds,
    String? question,
  }) async {
    if (interviewRequests.contains(targetSessionId)) return null;
    interviewRequests.add(targetSessionId);
    notifyListeners();
    try {
      final trimmedQuestion = question?.trim();
      final body = await space.api.post<Map<String, dynamic>>('$_path/reviews/interview', <String, Object?>{
        'targetSessionId': targetSessionId,
        'reviewIds': reviewIds,
        if (trimmedQuestion != null && trimmedQuestion.isNotEmpty) 'question': trimmedQuestion,
      }, sendWait);
      if (_disposed) return null;
      final interview = TeamReviewInterview.fromJson(body);
      await refresh(incremental: true);
      return interview;
    } finally {
      interviewRequests.remove(targetSessionId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 統籌頁的團隊工作膠囊要看驗證清單（有整合中的批次）：驗證事件與未寫事件的沿用要求都會觸發重讀。
  bool get watchVerify => _watchVerify;
  bool _watchVerify = false;
  bool _silentVerifyStale = false;

  set watchVerify(bool enabled) {
    if (_watchVerify == enabled) return;
    _watchVerify = enabled;
    if (!enabled || !_silentVerifyStale) return;
    // 統籌頁會在控制器通知中開啟監看，把補讀排到通知完成後。
    scheduleMicrotask(() {
      if (_watchVerify && _silentVerifyStale) unawaited(loadVerify());
    });
  }

  /// 讀取中又要讀（讀取途中又來了驗證事件）：讀完之後補讀一次，不在途中丟掉（不然最後一則完成事件落在讀取中時，
  /// 清單停在舊的狀態）。
  var _verifyAgain = false;

  Future<void> loadVerify() async {
    if (_disposed) return;
    if (loadingVerify) {
      _verifyAgain = true;
      return;
    }
    loadingVerify = true;
    final wasStale = _silentVerifyStale;
    _silentVerifyStale = false;
    notifyListeners();
    try {
      final body = await space.api.get<Map<String, dynamic>>('$_path/verify');
      if (_disposed) return;
      verify = TeamVerifyReport.fromJson(body);
      verifyError = null;
    } catch (failure) {
      // 讀不到時另外標出原因；上一次讀到的照舊留著。
      _silentVerifyStale = _silentVerifyStale || wasStale;
      if (!_disposed) verifyError = teamFailure(failure, '读取验证');
    } finally {
      loadingVerify = false;
      if (!_disposed) notifyListeners();
    }
    if (_verifyAgain && !_disposed) {
      _verifyAgain = false;
      await loadVerify();
    }
  }

  /// 要求驗證 [name]：[sessionId] 是照哪一位成員的工作目錄（null 是專案目錄）；[rerun] 不沿用相同內容已有的結果。
  /// 傳回後端的回應（`job`、`cached`、`position`、`text`）；同一項正在送出時傳回 null。
  Future<Map<String, dynamic>?> requestVerify(String name, {String? sessionId, bool rerun = false}) async {
    if (verifyRequests.contains(name)) return null;
    verifyRequests.add(name);
    notifyListeners();
    try {
      final body = await space.api.post<Map<String, dynamic>>('$_path/verify', {
        'name': name,
        'sessionId': ?sessionId,
        if (rerun) 'rerun': true,
      });
      await loadVerify();
      return body;
    } finally {
      verifyRequests.remove(name);
      if (!_disposed) notifyListeners();
    }
  }

  /// 驗證工作的日誌最後 [tail] 行（後端回的是純文字）。
  Future<String> verifyLog(String jobId, {int tail = 200}) async {
    final bytes = await space.api.bytes('$_path/verify/${Uri.encodeComponent(jobId)}/log?tail=$tail');
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// 修改成員的角色說明（空字串是清除）：後端回更新後的摘要。
  Future<void> updateRolePrompt(String sessionId, String text) async {
    if (savingRolePrompts.contains(sessionId)) return;
    savingRolePrompts.add(sessionId);
    notifyListeners();
    try {
      final body = await space.api.patch<Map<String, dynamic>>('$_path/members/${Uri.encodeComponent(sessionId)}', {
        'rolePrompt': text,
      });
      if (_disposed) return;
      // 照 addMember：後端回的就是改好的摘要，直接換上（沒有變動時修訂號不變，比新舊會略過）。
      final next = TeamSummary.fromJson(body, server: space.group);
      summary = next;
      space.putTeam(next);
      await refresh(incremental: true);
    } finally {
      savingRolePrompts.remove(sessionId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 修改成員名稱：後端校驗（去頭尾空白、1–60 字、不能換行、同團隊不重名）後回更新後的摘要；失敗時丟出後端的原因。
  Future<void> renameMember(String sessionId, String name) async {
    final body = await space.api.patch<Map<String, dynamic>>('$_path/members/${Uri.encodeComponent(sessionId)}', {
      'displayName': name,
    });
    if (_disposed) return;
    final next = TeamSummary.fromJson(body, server: space.group);
    summary = next;
    space.putTeam(next);
    notifyListeners();
    await refresh(incremental: true);
  }

  /// 單分支或按序批量合併團隊成員的 worktree 分支至主分支。預設只合併已提交的；[commitDirty] 是使用者選了「合并前
  /// 提交未提交的改动」（工作中、等你處理的成員由後端跳過）。
  Future<List<BranchMergeOutcome>> mergeBranches({
    List<String> sessionIds = const [],
    String mode = 'merge',
    bool commitDirty = false,
  }) async {
    if (merging) return const [];
    merging = true;
    notifyListeners();
    try {
      final body = await space.api.post<Map<String, dynamic>>('$_path/merge', {
        'sessionIds': sessionIds,
        'mode': mode,
        'commitDirty': commitDirty,
      });
      final list = [
        for (final item in body['results'] as List? ?? const [])
          if (item is Map) BranchMergeOutcome.fromJson(item.cast<String, dynamic>()),
      ];
      await Future.wait([refresh(incremental: true), loadChanges()]);
      return list;
    } finally {
      merging = false;
      if (!_disposed) notifyListeners();
    }
  }

  // ── 統籌休假與臨時統籌接口 ──

  String get _leaderLeavePath => '$_path/leader-leave';

  /// `POST L`：開始統籌休假，啟動新的臨時統籌會話並進入 `handingOver`。
  /// 選預設值（`default`／`auto`）時省略該啟動欄位；快速模式（`speed`）與與既有成員一致的 `args` 非空時一併送出。
  Future<TeamLeaderLeaveStartResult> startLeaderLeave({
    required String requestId,
    required int expectedEpoch,
    required String agent,
    int? until,
    String? profileId,
    String? model,
    String? effort,
    String? approvalMode,
    String? speed,
    int? contextWindow,
    List<String>? args,
    String? draftId,
    int? draftRevision,
    String? page,
    String? ownerKey,
  }) async {
    final cleanProfile = profileId?.trim();
    final cleanModel = (model != null && model.isNotEmpty && model != 'default') ? model : null;
    final cleanEffort = (effort != null && effort.isNotEmpty && effort != 'auto') ? effort : null;
    final cleanMode = (approvalMode != null && approvalMode.isNotEmpty && approvalMode != 'default')
        ? approvalMode
        : null;
    final cleanSpeed = (speed != null && speed.isNotEmpty && speed != 'auto') ? speed : null;
    final body = await space.api.post<Map<String, dynamic>>(_leaderLeavePath, {
      'requestId': requestId,
      'expectedEpoch': expectedEpoch,
      'until': until,
      'agent': agent,
      if (cleanProfile != null && cleanProfile.isNotEmpty) 'profileId': cleanProfile,
      'model': ?cleanModel,
      'effort': ?cleanEffort,
      'approvalMode': ?cleanMode,
      'speed': ?cleanSpeed,
      if (contextWindow != null && contextWindow > 0) 'contextWindow': contextWindow,
      if (args != null && args.isNotEmpty) 'args': args,
      if (draftId != null && draftId.isNotEmpty) 'draftId': draftId,
      'draftRevision': ?draftRevision,
      'page': ?page,
      'ownerKey': ?ownerKey,
    });
    final result = TeamLeaderLeaveStartResult.fromJson(body);
    await refresh(incremental: true);
    return result;
  }

  /// `POST L/{termId}/return`：要求統籌銷假回歸，進入 `returning`。
  Future<TeamLeaderLeaveStartResult> requestLeaderReturn(
    String termId, {
    required String requestId,
    required int expectedEpoch,
    required int expectedRevision,
    String? draftId,
    int? draftRevision,
    String? page,
    String? ownerKey,
  }) async {
    final body = await space.api.post<Map<String, dynamic>>('$_leaderLeavePath/${Uri.encodeComponent(termId)}/return', {
      'requestId': requestId,
      'expectedEpoch': expectedEpoch,
      'expectedRevision': expectedRevision,
      if (draftId != null && draftId.isNotEmpty) 'draftId': draftId,
      'draftRevision': ?draftRevision,
      'page': ?page,
      'ownerKey': ?ownerKey,
    });
    final result = TeamLeaderLeaveStartResult.fromJson(body);
    await refresh(incremental: true);
    return result;
  }

  /// `GET L/{termId}`：讀取任期詳情、交接包、壓縮摘要與最近一次結果。
  Future<TeamLeaderTermDetail> loadLeaderLeaveTerm(String termId, {String? cursor}) async {
    loadingLeaderTerm = true;
    leaderTermError = null;
    final requestedStage = summary?.leaderVacation?.id == termId ? summary?.leaderVacation?.handoffStage : null;
    notifyListeners();
    var succeeded = false;
    try {
      final query = cursor != null && cursor.isNotEmpty ? '?cursor=${Uri.encodeQueryComponent(cursor)}' : '';
      final body = await space.api.get<Map<String, dynamic>>('$_leaderLeavePath/${Uri.encodeComponent(termId)}$query');
      final detail = TeamLeaderTermDetail.fromJson(body);
      if (!_disposed) {
        if (cursor != null && cursor.isNotEmpty && leaderTermDetail?.termId == detail.termId) {
          final prevItems = leaderTermDetail?.handoff?.items ?? const <TeamHandoffItem>[];
          final nextHandoff = detail.handoff == null
              ? leaderTermDetail?.handoff
              : TeamHandoffPackage(
                  direction: detail.handoff!.direction,
                  revision: detail.handoff!.revision,
                  asOfSeq: detail.handoff!.asOfSeq,
                  note: detail.handoff!.note ?? leaderTermDetail?.handoff?.note,
                  items: [...prevItems, ...detail.handoff!.items],
                  totalItems: detail.handoff!.totalItems ?? leaderTermDetail?.handoff?.totalItems,
                  nextCursor: detail.handoff!.nextCursor,
                  deltaNextCursor: detail.handoff!.deltaNextCursor ?? leaderTermDetail?.handoff?.deltaNextCursor,
                  compactSummary: detail.handoff!.compactSummary ?? leaderTermDetail?.handoff?.compactSummary,
                );
          leaderTermDetail = TeamLeaderTermDetail(
            termId: detail.termId,
            phase: detail.phase,
            revision: detail.revision,
            leadershipEpoch: detail.leadershipEpoch,
            since: detail.since,
            until: detail.until,
            endedAt: detail.endedAt ?? leaderTermDetail?.endedAt,
            handoffRevision: detail.handoffRevision ?? leaderTermDetail?.handoffRevision,
            startRequestId: detail.startRequestId ?? leaderTermDetail?.startRequestId,
            primarySessionId: detail.primarySessionId,
            deputySessionId: detail.deputySessionId,
            effectiveLeaderSessionId: detail.effectiveLeaderSessionId,
            handoff: nextHandoff,
            lastResult: detail.lastResult,
          );
        } else {
          leaderTermDetail = detail;
        }
        leaderTermError = null;
        if (detail.termId.isNotEmpty) {
          _lastSeenLeaderTermId = detail.termId;
        }
        _loadedLeaderHandoffStage = requestedStage;
        final currentVac = summary?.leaderVacation;
        if (currentVac != null &&
            leaderTermDetail != null &&
            !isLeaderTermDetailStale(leaderTermDetail!, currentVac) &&
            (currentVac.handoffStage == null || currentVac.handoffStage == _loadedLeaderHandoffStage)) {
          _syncedLeaderTermKey = _leaderTermSyncKey(currentVac);
        }
      }
      succeeded = true;
      return leaderTermDetail ?? detail;
    } catch (failure) {
      if (!_disposed) leaderTermError = leaderLeaveFailureMessage(failure, fallbackAction: '读取交接详情');
      rethrow;
    } finally {
      loadingLeaderTerm = false;
      if (!_disposed) {
        notifyListeners();
        // 載入在途期間若摘要已更新（例如 revision／until／handoffStage 推進），依最新摘要補讀一次。
        final currentVac = summary?.leaderVacation;
        if (succeeded &&
            leaderTermDetail != null &&
            currentVac != null &&
            (isLeaderTermDetailStale(leaderTermDetail!, currentVac) ||
                (currentVac.handoffStage != null && currentVac.handoffStage != _loadedLeaderHandoffStage))) {
          _syncLeaderTermDetail(summary);
        }
      }
    }
  }

  /// `POST L/drafts/generate`：請當值統籌（去程原席／回程代理）撰寫交接說明。
  Future<TeamLeaderHandoffDraft> generateLeaderHandoffDraft({
    required String requestId,
    required String direction,
    String? termId,
    required int expectedEpoch,
    int? expectedDraftRevision,
    String? page,
    String? ownerKey,
  }) async {
    final body = await space.api.post<Map<String, dynamic>>('$_leaderLeavePath/drafts/generate', {
      'requestId': requestId,
      'direction': direction,
      if (termId != null && termId.isNotEmpty) 'termId': termId,
      'expectedEpoch': expectedEpoch,
      'expectedDraftRevision': ?expectedDraftRevision,
      'page': ?page,
      'ownerKey': ?ownerKey,
    });
    final draft = TeamLeaderHandoffDraft.fromJson({...body, 'direction': body['direction'] ?? direction});
    await refresh(incremental: true);
    return draft;
  }

  /// `GET L/drafts/current?direction=outbound|inbound`：讀取目前交接說明草稿正文與狀態。
  Future<TeamLeaderHandoffDraft?> loadLeaderHandoffDraft({required String direction}) async {
    final body = await space.api.get<Map<String, dynamic>>(
      '$_leaderLeavePath/drafts/current?direction=${Uri.encodeQueryComponent(direction)}',
    );
    final raw = body['draft'];
    if (raw is! Map) return null;
    return TeamLeaderHandoffDraft.fromJson(raw.cast<String, dynamic>());
  }

  /// `PUT L/drafts/current`：手動建立、編輯或清空交接說明草稿（不叫 CLI）。
  Future<TeamLeaderHandoffDraft> saveLeaderHandoffDraft({
    required String requestId,
    required String direction,
    String? termId,
    required int expectedEpoch,
    required int expectedDraftRevision,
    required String text,
    String? page,
    String? ownerKey,
  }) async {
    final body = await space.api.put<Map<String, dynamic>>('$_leaderLeavePath/drafts/current', {
      'requestId': requestId,
      'direction': direction,
      if (termId != null && termId.isNotEmpty) 'termId': termId,
      'expectedEpoch': expectedEpoch,
      'expectedDraftRevision': expectedDraftRevision,
      'text': text,
      'page': ?page,
      'ownerKey': ?ownerKey,
    });
    final raw = body['draft'] is Map ? (body['draft'] as Map).cast<String, dynamic>() : body;
    return TeamLeaderHandoffDraft.fromJson(raw);
  }

  /// `PATCH L/{termId}`：僅在 `active` 時修改回歸時間或改為手動銷假（`until: null`）。
  /// 收到 409 `stale_revision` 時先重讀團隊狀態；若已是預期回歸時間則視為成功。
  Future<TeamLeaderVacation> updateLeaderLeaveUntil(
    String termId, {
    required String requestId,
    required int expectedRevision,
    required int? until,
    String? page,
    String? ownerKey,
  }) async {
    try {
      final body = await space.api.patch<Map<String, dynamic>>('$_leaderLeavePath/${Uri.encodeComponent(termId)}', {
        'requestId': requestId,
        'expectedRevision': expectedRevision,
        'until': until,
        'page': ?page,
        'ownerKey': ?ownerKey,
      });
      final raw = body['leaderVacation'] is Map ? (body['leaderVacation'] as Map).cast<String, dynamic>() : body;
      final vac = TeamLeaderVacation.fromJson(raw);
      if (!_disposed && leaderTermDetail?.termId == termId) {
        _autoLoadedOverdueKey = null;
        _syncedLeaderTermKey = null;
        unawaited(loadLeaderLeaveTerm(termId).then((_) {}, onError: (_) {}));
      }
      await refresh(incremental: true);
      return vac;
    } catch (failure) {
      if (isLeaderLeaveStaleRevisionError(failure)) {
        try {
          await refresh(incremental: true);
        } catch (_) {}
        final matched = matchUpdatedLeaderLeaveUntil(
          summary,
          termId: termId,
          expectedUntil: until,
          priorRevision: expectedRevision,
        );
        if (matched != null) {
          if (!_disposed && leaderTermDetail?.termId == termId) {
            _autoLoadedOverdueKey = null;
            _syncedLeaderTermKey = null;
            _syncLeaderTermDetail(summary);
          }
          return matched;
        }
      }
      rethrow;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    space.removeListener(_spaceChanged);
    for (final timer in _answeredWaitTimers.values) {
      timer.cancel();
    }
    _answeredWaitTimers.clear();
    for (final timer in _answeredApprovalTimers.values) {
      timer.cancel();
    }
    _answeredApprovalTimers.clear();
    final again = _again;
    _again = null;
    if (again != null && !again.isCompleted) again.complete();
    super.dispose();
  }
}
