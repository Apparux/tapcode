// 團隊需求流程圖狀態控制器（`GET /api/v1/teams/{id}/flow?view=diagram` 與 `POST /api/v1/teams/{id}/waits/{wid}/resolve`）：
// - 管理當前選取的需求 ID、已結束需求展開狀態、選取的步驟節點 ID 與右欄模式（方案正文／本需求摘要）；
// - 明確傳入 `requirement` 遇後端回 404 時自動清除選取並重讀一次，避免已刪除或不存在的需求卡在錯誤頁；
// - 提交方案確認（o1 批准、o2 必填 1–1000 字退回意見）與返工上限決定（o1 再試一次、o2 必選候選成員換人做、o3 先停下）：
//   指紋涵蓋 `(waitId, optionId, revision, 正規化意見, 接手成員)`，網路逾時重試沿用原 `requestId`，修改內容自動換新編號，
//   遇 409 重新讀取最新狀態，只接受當前 `teamId`、當前需求與最後一次請求的回應；
// - 不定時讀取：團隊推送有變動、重新連線、畫面重新可見時才讀。停著不動時每分鐘只把快照的 `asOf` 往前推，
//   「已进行 12 分钟」之類的經過時間由本地算，不為了時間發請求；
// - 沒有 `teamFlowGates` 能力時拒絕送出決定並唯讀呈現狀態。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../api/events.dart' show Link;
import '../logic/team_flow_diagram.dart';
import 'team_flow.dart' show FlowWaitFeedback, FlowWaitFeedbackTone;

enum FlowRightPaneTab { planDocument, summary }

typedef FlowDiagramFetcher = Future<Map<String, Object?>> Function({
  required String teamId,
  String? requirementId,
  required int ended,
});

class TeamFlowDiagramController extends ChangeNotifier {
  TeamFlowDiagramController({
    required this.api,
    required this.teamId,
    bool diagramSupported = true,
    bool gatesSupported = true,
    Link initialLink = Link.online,
    this.endedLimit = 500,
    this.debounce = const Duration(milliseconds: 300),
    this.tick = const Duration(seconds: 60),
    this.staleAfter = const Duration(seconds: 60),
    this.controlContext,
    this.requestIdGenerator,
    this.fetcher,
    FlowDiagramSnapshot? initialSnapshot,
    String? initialSelectedNodeId,
  }) : _link = initialLink,
       snapshot = initialSnapshot,
       _received = initialSnapshot,
       _selectedRequirementId = initialSnapshot?.selected?.id,
       _selectedNodeId = initialSelectedNodeId {
    _diagramSupported = diagramSupported;
    _gatesSupported = gatesSupported;
    if (initialSnapshot != null) {
      _receivedAt = _lastSyncedAt = clock.now();
      _syncRightTabWithSnapshot(initialSnapshot, resetSelection: false);
    }
  }

  final Api api;
  final String teamId;
  final int endedLimit;
  final Duration debounce;

  /// 畫面可見時多久推進一次經過時間（只在本地算，不讀取）。
  final Duration tick;

  /// 一次讀取超過這段時間還沒有結果，畫面就標示尚未同步；離開畫面超過這段時間再回來，重讀一次。
  final Duration staleAfter;
  final ({String? page, String? ownerKey}) Function()? controlContext;
  final String Function()? requestIdGenerator;

  /// 測試或預覽覆寫資料讀取函式（未提供時走 `api.get`）。
  final FlowDiagramFetcher? fetcher;

  /// 畫面用的快照：內容與最近一次收到的相同，`asOf` 照本地經過的時間推進。
  FlowDiagramSnapshot? snapshot;

  /// 最近一次收到的快照與收到的時刻（比較新舊要用原本的 `asOf`）。
  FlowDiagramSnapshot? _received;
  DateTime? _receivedAt;
  bool loading = false;
  String? error;
  bool unauthorized = false;

  late bool _diagramSupported;
  bool get diagramSupported => _diagramSupported;

  late bool _gatesSupported;
  bool get gatesSupported => _gatesSupported;

  Link _link;
  Link get link => _link;

  DateTime? _lastSyncedAt;
  DateTime? get lastSyncedAt => _lastSyncedAt;

  /// 從何時開始等一次讀取的結果；讀到之後是 null。
  DateTime? _waitingSince;

  String? _selectedRequirementId;
  String? get selectedRequirementId => _selectedRequirementId ?? snapshot?.selected?.id;

  String? _selectedNodeId;
  String? get selectedNodeId => _selectedNodeId;

  bool _endedExpanded = false;
  bool get endedExpanded => _endedExpanded;

  bool _prefixExpanded = false;
  bool get prefixExpanded => _prefixExpanded;

  bool _preGateExpanded = false;
  bool get preGateExpanded => _preGateExpanded;

  final Set<String> _expandedChainRoots = <String>{};
  Set<String> get expandedChainRoots => Set.unmodifiable(_expandedChainRoots);

  FlowRightPaneTab _rightTab = FlowRightPaneTab.summary;
  FlowRightPaneTab get rightTab => _rightTab;

  String? _lastPlanGateWaitId;

  /// 正在提交決定的關卡 `waitId` 與 `optionId`。
  String? resolvingWaitId;
  String? resolvingOptionId;
  FlowWaitFeedback? waitFeedback;

  bool get isResolvingWait => resolvingWaitId != null;

  /// 依 `(waitId, optionId, revision, normalizedComment, memberId)` 暫存尚未確認結果的 `requestId`。
  final Map<(String, String, int, String, String), String> _pendingRequestIds = {};
  int _requestSeq = 0;
  int _resolveIssued = 0;
  final math.Random _rng = math.Random();

  bool _visible = false;
  bool _manualVisible = false;
  final Set<Object> _visibleOwners = <Object>{};
  bool get visible => _visible;

  bool _dirty = false;
  bool _pendingReload = false;
  bool _disposed = false;
  int _issued = 0;
  int? _seenSeq;
  int? _seenRevision;
  Timer? _debounceTimer;
  Timer? _tickTimer;

  bool get isOffline => _link != Link.online;

  /// 有變動要讀、過了 [staleAfter] 仍沒有結果。沒有變動時不算：連線正常時有變動一定會推送。
  bool get isStale {
    final since = _waitingSince;
    return snapshot != null && since != null && clock.now().difference(since) > staleAfter;
  }

  bool get isStaleOrOffline => isOffline || isStale;

  bool get actionsDisabled => isStaleOrOffline || (snapshot != null && error != null);

  void setCapabilities({required bool diagramSupported, required bool gatesSupported}) {
    if (_disposed) return;
    final changed = _diagramSupported != diagramSupported || _gatesSupported != gatesSupported;
    if (!changed) return;
    _diagramSupported = diagramSupported;
    _gatesSupported = gatesSupported;
    if (_diagramSupported && _visible && snapshot == null) {
      unawaited(load());
    }
    notifyListeners();
  }

  void setVisibleFor(Object token, bool value) {
    if (_disposed) return;
    if (value) {
      _visibleOwners.add(token);
    } else {
      _visibleOwners.remove(token);
    }
    _applyVisible(_manualVisible || _visibleOwners.isNotEmpty);
  }

  void clearVisibleFor(Object token) {
    if (_disposed) return;
    if (_visibleOwners.remove(token)) {
      _applyVisible(_manualVisible || _visibleOwners.isNotEmpty);
    }
  }

  void setVisible(bool value) {
    if (_disposed) return;
    _manualVisible = value;
    _applyVisible(_manualVisible || _visibleOwners.isNotEmpty);
  }

  void _applyVisible(bool value) {
    if (_disposed || _visible == value) return;
    _visible = value;
    if (!value) {
      if ((_debounceTimer?.isActive ?? false) || _pendingReload) {
        _dirty = true;
      }
      _tickTimer?.cancel();
      _debounceTimer?.cancel();
      _tickTimer = null;
      _debounceTimer = null;
      _waitingSince = null;
      return;
    }
    _tickTimer?.cancel();
    _tickTimer = Timer.periodic(tick, (_) => _advance());
    if (!_diagramSupported) return;
    final synced = _lastSyncedAt;
    if (snapshot == null ||
        _dirty ||
        _pendingReload ||
        synced == null ||
        clock.now().difference(synced) >= staleAfter) {
      unawaited(load());
    }
  }

  /// 把畫面用的快照推進到現在。斷線時停在最後同步的時刻：不知道那項工作是否還在進行。
  /// 上一次讀取失敗時重試：之後不一定還有推送來觸發。
  void _advance() {
    if (_disposed || !_visible || !_diagramSupported || isOffline) return;
    if (error != null && !unauthorized && !loading) unawaited(load());
    final received = _received;
    final at = _receivedAt;
    if (received == null || at == null) return;
    final elapsed = clock.now().difference(at).inMilliseconds;
    if (elapsed > 0) snapshot = received.withAsOf(received.asOf + elapsed);
    notifyListeners();
  }

  void noteLink(Link next) {
    if (_disposed || _link == next) return;
    final wasOffline = _link != Link.online;
    _link = next;
    if (wasOffline && next == Link.online && _diagramSupported) {
      if (_visible) {
        unawaited(load());
      } else {
        _dirty = true;
      }
    }
    notifyListeners();
  }

  void noteTeam({required int lastSeq, required int revision}) {
    if (_disposed || !_diagramSupported) return;
    // 第一次收到推送時沒有前一次可比，跟手上的快照比：讀取之後、第一次推送之前的變動不會再推送一次。
    final received = _received;
    final advanced = _seenSeq == null
        ? received != null && received.revision > 0 && revision > received.revision
        : lastSeq > _seenSeq! || revision > _seenRevision!;
    _seenSeq = lastSeq;
    _seenRevision = revision;
    if (!advanced) return;
    if (!_visible) {
      _dirty = true;
      return;
    }
    if (loading) {
      _pendingReload = true;
      return;
    }
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, () {
      if (!_disposed && _visible) unawaited(load());
    });
  }

  /// 切換當前檢視的需求（若已載入的是同一需求則不重設節點選取，否則清空舊節點選取並讀取新需求）。
  Future<void> selectRequirement(String requirementId) async {
    if (_disposed || requirementId.isEmpty) return;
    if (_selectedRequirementId == requirementId && snapshot?.selected?.id == requirementId) return;
    _selectedRequirementId = requirementId;
    _selectedNodeId = null;
    _prefixExpanded = false;
    _preGateExpanded = false;
    _expandedChainRoots.clear();
    waitFeedback = null;
    notifyListeners();
    await load();
  }

  /// 點選或取消點選流程圖中的步驟節點（內容背景更新時若該節點仍在圖中則保持選取不跳）。
  void selectNode(String? nodeId) {
    if (_disposed || _selectedNodeId == nodeId) return;
    _selectedNodeId = nodeId;
    notifyListeners();
  }

  /// 依任務 ID 或任務代號在當前已載入的需求流程圖中定位並選取對應節點（回傳是否命中）。
  bool selectTaskOrCode(String taskIdOrCode, {String? fallbackCode}) {
    if (_disposed || taskIdOrCode.isEmpty) return false;
    final sel = snapshot?.selected;
    if (sel == null) return false;
    for (final n in sel.nodes) {
      if (n.id == taskIdOrCode ||
          n.id == 'task:$taskIdOrCode' ||
          n.taskCode == taskIdOrCode ||
          (fallbackCode != null &&
              fallbackCode.isNotEmpty &&
              (n.id == 'task:$fallbackCode' || n.taskCode == fallbackCode))) {
        selectNode(n.id);
        return true;
      }
    }
    return false;
  }

  /// 切換至第一筆有待決等待項目的需求。
  Future<void> selectFirstPendingRequirement() async {
    if (_disposed) return;
    final snap = snapshot;
    if (snap == null) return;
    final current = snap.selectedRequirementRow;
    if (current != null && current.isPending) return;
    for (final req in snap.requirements) {
      if (req.isPending) {
        await selectRequirement(req.id);
        return;
      }
    }
  }

  void setRightTab(FlowRightPaneTab tab) {
    if (_disposed || _rightTab == tab) return;
    _rightTab = tab;
    notifyListeners();
  }

  void togglePrefixExpanded() {
    if (_disposed) return;
    _prefixExpanded = !_prefixExpanded;
    notifyListeners();
  }

  void togglePreGateExpanded() {
    if (_disposed) return;
    _preGateExpanded = !_preGateExpanded;
    notifyListeners();
  }

  void toggleChainHistory(String chainRootId) {
    if (_disposed) return;
    if (!_expandedChainRoots.remove(chainRootId)) {
      _expandedChainRoots.add(chainRootId);
    }
    notifyListeners();
  }

  Future<void> toggleEndedExpanded() async {
    if (_disposed) return;
    _endedExpanded = !_endedExpanded;
    notifyListeners();
    if (_endedExpanded && (snapshot == null || (snapshot!.ended.total > 0 && snapshot!.ended.items.isEmpty))) {
      await load();
    }
  }

  void clearWaitFeedback() {
    if (_disposed || waitFeedback == null) return;
    waitFeedback = null;
    notifyListeners();
  }

  String _buildPath({String? requirementId, required int ended}) {
    final params = <String, String>{
      'view': 'diagram',
      if (requirementId != null && requirementId.isNotEmpty) 'requirement': requirementId,
      'ended': '$ended',
    };
    final query = Uri(queryParameters: params).query;
    return '/teams/${Uri.encodeComponent(teamId)}/flow?$query';
  }

  void _syncRightTabWithSnapshot(FlowDiagramSnapshot next, {required bool resetSelection}) {
    final sel = next.selected;
    if (sel == null) {
      _selectedNodeId = null;
      _rightTab = FlowRightPaneTab.summary;
      _lastPlanGateWaitId = null;
      return;
    }
    // 若先前選取的節點仍存在於新快照中，保留選取不跳動；若已消失才退回未選取。
    if (resetSelection) {
      _selectedNodeId = null;
    } else if (_selectedNodeId != null && !sel.nodeById.containsKey(_selectedNodeId)) {
      _selectedNodeId = null;
    }
    final planGate = sel.openPlanGate;
    if (planGate != null && planGate.document != null) {
      if (_lastPlanGateWaitId != planGate.waitId) {
        _lastPlanGateWaitId = planGate.waitId;
        _rightTab = FlowRightPaneTab.planDocument;
      }
    } else {
      _lastPlanGateWaitId = null;
      _rightTab = FlowRightPaneTab.summary;
    }
  }

  Future<void> load({bool retried404 = false}) async {
    if (_disposed || !_diagramSupported) return;
    final id = ++_issued;
    final reqId = _selectedRequirementId;
    final ended = _endedExpanded ? endedLimit : 0;
    _dirty = false;
    _pendingReload = false;
    _debounceTimer?.cancel();
    _waitingSince ??= clock.now();
    loading = true;
    notifyListeners();

    try {
      final Map<String, Object?> body;
      if (fetcher != null) {
        body = await fetcher!(teamId: teamId, requirementId: reqId, ended: ended);
      } else {
        final raw = await api.get<Map<String, dynamic>>(_buildPath(requirementId: reqId, ended: ended));
        body = raw.cast<String, Object?>();
      }
      if (_disposed || id != _issued) return;
      final next = FlowDiagramSnapshot.fromJson(body);
      if (next.teamId.isNotEmpty && next.teamId != teamId) return;
      final switchedReq = snapshot?.selected?.id != next.selected?.id;
      if (flowDiagramSnapshotAccept(next, _received)) {
        snapshot = _received = next;
        _receivedAt = clock.now();
        _selectedRequirementId = next.selected?.id;
        _syncRightTabWithSnapshot(next, resetSelection: switchedReq);
      }
      _lastSyncedAt = clock.now();
      _waitingSince = null;
      error = null;
      unauthorized = false;
    } catch (failure) {
      if (_disposed || id != _issued) return;
      if (failure is ApiError && failure.status == 404 && reqId != null && !retried404) {
        // 明選的需求不存在時清除選取並重讀預設第一筆需求。
        _selectedRequirementId = null;
        _selectedNodeId = null;
        loading = false;
        await load(retried404: true);
        return;
      }
      debugPrint('[team-flow-diagram] load failed ($teamId): $failure');
      if (failure is ApiError) {
        if (failure.status == 401 || failure.status == 403) {
          unauthorized = true;
          error = '没有权限查看需求流程';
        } else if (failure.status == 404) {
          error = '团队不存在';
        } else {
          error = '读取需求流程失败，请稍后重试';
        }
      } else {
        error = '读取需求流程失败，请稍后重试';
      }
    } finally {
      if (!_disposed && id == _issued) {
        loading = false;
        if (_pendingReload && !_visible) {
          _dirty = true;
          _pendingReload = false;
        }
        notifyListeners();
        if (_pendingReload && _visible && _diagramSupported) {
          _pendingReload = false;
          unawaited(load());
        }
      }
    }
  }

  String _nextRequestId() {
    final custom = requestIdGenerator;
    if (custom != null) return custom();
    final ts = clock.now().millisecondsSinceEpoch;
    final seq = ++_requestSeq;
    final rand = _rng.nextInt(0x7fffffff).toRadixString(16).padLeft(8, '0');
    return 'req-$ts-$seq-$rand';
  }

  static String normalizeGateComment(String? raw) {
    if (raw == null) return '';
    return raw.trim().replaceAll(RegExp(r'\r\n?'), '\n');
  }

  static bool _isControlDenied(ApiError failure) {
    if (failure.status != 409) return false;
    final code = failure.code;
    if (code == 'wait_conflict' || code == 'request_conflict') return false;
    if (code == 'control_denied' || code == 'control_required') return true;
    final msg = failure.message;
    return msg.contains('输入权') || msg.contains('控制权') || msg.contains('切换到这台');
  }

  /// 校驗關卡決定必填欄位，回傳錯誤訊息（通過時為 null）。
  static String? validateGateSubmission({
    required FlowDiagramNode wait,
    required String optionId,
    String? comment,
    String? memberId,
  }) {
    final normComment = normalizeGateComment(comment);
    if (wait.gateType == 'plan') {
      if (optionId == 'o2') {
        if (normComment.isEmpty) return '请填写退回意见';
        if (normComment.runes.length > 1000) return '退回意见不能超过 1000 字';
      } else if (normComment.runes.length > 1000) {
        return '意见不能超过 1000 字';
      }
    } else if (wait.gateType == 'rework') {
      if (optionId == 'o2') {
        final picked = memberId?.trim() ?? '';
        if (picked.isEmpty) return '请选择接手成员';
        if (wait.candidateIds.isNotEmpty && !wait.candidateIds.contains(picked)) {
          return '所选成员当前不可接手，请重新选择';
        }
      }
    }
    return null;
  }

  /// 提交方案確認或返工上限決定（`POST /teams/{id}/waits/{waitId}/resolve`）。
  Future<bool> resolveGateWait({
    required FlowDiagramNode wait,
    required FlowDiagramWaitOption option,
    String? comment,
    String? memberId,
    ValueChanged<ApiError>? onControlDenied,
  }) async {
    final snap = snapshot;
    if (_disposed ||
        !_diagramSupported ||
        !_gatesSupported ||
        actionsDisabled ||
        resolvingWaitId != null ||
        snap == null) {
      return false;
    }
    final wid = wait.waitId;
    final revision = wait.revision;
    if (!wait.isOpenWait || wid == null || wid.isEmpty || revision == null || option.id.isEmpty) {
      return false;
    }

    final validationError = validateGateSubmission(
      wait: wait,
      optionId: option.id,
      comment: comment,
      memberId: memberId,
    );
    if (validationError != null) {
      waitFeedback = FlowWaitFeedback(message: validationError, tone: FlowWaitFeedbackTone.error, waitId: wait.id);
      notifyListeners();
      return false;
    }

    final normComment = normalizeGateComment(comment);
    final normMember = (wait.gateType == 'rework' && option.id == 'o2') ? (memberId?.trim() ?? '') : '';
    final sendComment = wait.gateType == 'plan' && normComment.isNotEmpty ? normComment : '';

    final fpKey = (wid, option.id, revision, sendComment, normMember);
    final requestId = _pendingRequestIds.putIfAbsent(fpKey, _nextRequestId);
    final control = controlContext?.call();
    final issuedReqId = snap.selected?.id;
    final resolveTicket = ++_resolveIssued;

    final body = <String, Object?>{
      'optionId': option.id,
      'revision': revision,
      'requestId': requestId,
      if (control?.page != null && control!.page!.isNotEmpty) 'page': control.page,
      if (control?.ownerKey != null && control!.ownerKey!.isNotEmpty) 'ownerKey': control.ownerKey,
      if (sendComment.isNotEmpty) 'comment': sendComment,
      if (normMember.isNotEmpty) 'memberId': normMember,
    };

    resolvingWaitId = wid;
    resolvingOptionId = option.id;
    waitFeedback = null;
    notifyListeners();

    final path = '/teams/${Uri.encodeComponent(teamId)}/waits/${Uri.encodeComponent(wid)}/resolve';
    try {
      final raw = await api.post<Object?>(path, body);
      if (resolveTicket == _resolveIssued) {
        resolvingWaitId = null;
        resolvingOptionId = null;
      }
      if (_disposed || resolveTicket != _resolveIssued || selectedRequirementId != issuedReqId) {
        if (!_disposed) notifyListeners();
        return false;
      }
      _pendingRequestIds.removeWhere((k, _) => k.$1 == wid);
      var resolvedLabel = option.label;
      if (raw is Map && raw['wait'] is Map) {
        final wMap = raw['wait'] as Map;
        if (wMap['resolution'] is Map && wMap['resolution']['label'] is String) {
          final srvLabel = (wMap['resolution']['label'] as String).trim();
          if (srvLabel.isNotEmpty) resolvedLabel = srvLabel;
        }
      }
      waitFeedback = FlowWaitFeedback(
        message: '已确认「$resolvedLabel」，已通知统筹',
        tone: FlowWaitFeedbackTone.success,
        waitId: wait.id,
      );
      notifyListeners();
      await load();
      return true;
    } on ApiError catch (failure) {
      if (resolveTicket == _resolveIssued) {
        resolvingWaitId = null;
        resolvingOptionId = null;
      }
      if (_disposed || resolveTicket != _resolveIssued || selectedRequirementId != issuedReqId) {
        if (!_disposed) notifyListeners();
        return false;
      }

      if (failure.status == 400) {
        _pendingRequestIds.remove(fpKey);
        final msg = failure.message.trim().isNotEmpty ? failure.message.trim() : '提交内容有误，请检查后重试';
        waitFeedback = FlowWaitFeedback(message: msg, tone: FlowWaitFeedbackTone.error, waitId: wait.id);
        notifyListeners();
        return false;
      }

      if (failure.status == 409) {
        if (_isControlDenied(failure)) {
          onControlDenied?.call(failure);
          waitFeedback = FlowWaitFeedback(
            message: '当前设备未持有统筹输入权，请先切换到这台后再操作',
            tone: FlowWaitFeedbackTone.neutral,
            waitId: wait.id,
            optionId: option.id,
            needsControl: true,
          );
          notifyListeners();
          return false;
        }
        // 409 狀態變更、request_conflict 或候選成員失效：清除舊指紋並重讀最新狀態，不自動重送修改。
        _pendingRequestIds.removeWhere((k, _) => k.$1 == wid);
        final msg = failure.code == 'request_conflict' ? '提交内容与上次请求不一致，已刷新最新状态' : '$wid 状态已更新或人选已变更，已刷新最新状态';
        waitFeedback = FlowWaitFeedback(message: msg, tone: FlowWaitFeedbackTone.neutral, waitId: wait.id);
        notifyListeners();
        await load();
        return false;
      }

      if (failure.status == 401 || failure.status == 403) {
        waitFeedback = FlowWaitFeedback(message: '没有权限提交此决定', tone: FlowWaitFeedbackTone.error, waitId: wait.id);
        notifyListeners();
        return false;
      }

      if (failure.status == 404) {
        _pendingRequestIds.removeWhere((k, _) => k.$1 == wid);
        waitFeedback = FlowWaitFeedback(
          message: '$wid 已不存在，已刷新最新状态',
          tone: FlowWaitFeedbackTone.neutral,
          waitId: wait.id,
        );
        notifyListeners();
        await load();
        return false;
      }

      if (failure.transient) {
        // 網路逾時或暫時性錯誤：保留 _pendingRequestIds[fpKey]，重試時重用原 requestId。
        waitFeedback = FlowWaitFeedback(
          message: '网络异常，未能确认提交结果，请重试',
          tone: FlowWaitFeedbackTone.error,
          waitId: wait.id,
          optionId: option.id,
          canRetry: true,
        );
        notifyListeners();
        return false;
      }

      _pendingRequestIds.remove(fpKey);
      waitFeedback = FlowWaitFeedback(message: '提交失败，请刷新后重试', tone: FlowWaitFeedbackTone.error, waitId: wait.id);
      notifyListeners();
      return false;
    } catch (failure) {
      if (_disposed || resolveTicket != _resolveIssued) return false;
      debugPrint('[team-flow-diagram] resolveGateWait unexpected error ($wid): $failure');
      resolvingWaitId = null;
      resolvingOptionId = null;
      waitFeedback = FlowWaitFeedback(
        message: '提交失败，请重试',
        tone: FlowWaitFeedbackTone.error,
        waitId: wait.id,
        optionId: option.id,
        canRetry: true,
      );
      notifyListeners();
      return false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _debounceTimer?.cancel();
    _tickTimer?.cancel();
    super.dispose();
  }
}
