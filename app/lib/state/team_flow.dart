// 團隊流程的狀態控制器（GET /api/v1/teams/{id}/flow 與 POST /api/v1/teams/{id}/waits/{wid}/resolve）：
// - 首次可見讀取一致快照（只讀不看輸入權，不帶 page／ownerKey）；
// - 收到團隊推送（revision／lastSeq 前進）採 300ms 尾端防抖重取，讀取中又有變動則讀完後再補一次；
// - 只接受 revision 較新（或同 revision 且 asOf 不更舊）的快照，晚到的舊回應直接丟棄；
// - 追蹤 WebSocket 連線狀態與最後成功同步時間：斷線或超過 60 秒未成功同步標出最後同步時間並停用操作，重連立即重取；
// - 可見時每 60 秒定時重取一次，不可見時停止計時；
// - 舊核心判斷一律看 `/info` 的 `capabilities.teamFlow`，不用 `/flow` 回 404（團隊不存在也是 404）；
// - 共同等待直接選擇提交時防連點、網路異常重試沿用同一 `requestId`、409 衝突重取快照並提示已由其他設備處理或缺少統籌輸入權。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../api/events.dart' show Link;
import '../logic/team_flow.dart';

/// 共同等待提交後的狀態回饋層級（遵守琥珀色規則：成功用綠、衝突／無輸入權用中性灰、錯誤用危險色，皆不使用琥珀色）。
enum FlowWaitFeedbackTone { success, neutral, error }

/// 共同等待處理回饋（於流程頁頂部顯示，等待自快照移出後仍保留至關閉或下次操作）。
class FlowWaitFeedback {
  const FlowWaitFeedback({
    required this.message,
    required this.tone,
    this.waitId,
    this.optionId,
    this.canRetry = false,
    this.needsControl = false,
  });

  final String message;
  final FlowWaitFeedbackTone tone;
  final String? waitId;
  final String? optionId;
  final bool canRetry;
  final bool needsControl;
}

class TeamFlowController extends ChangeNotifier {
  TeamFlowController({
    required this.api,
    required this.teamId,
    bool supported = true,
    Link initialLink = Link.online,
    this.endedLimit = 20,
    this.debounce = const Duration(milliseconds: 300),
    this.poll = const Duration(seconds: 60),
    this.staleAfter = const Duration(seconds: 60),
    this.controlContext,
    this.requestIdGenerator,
  }) : _flowSupported = supported,
       _link = initialLink;

  final Api api;
  final String teamId;
  final int endedLimit;
  final Duration debounce;
  final Duration poll;
  final Duration staleAfter;

  /// 提供統籌串流的 `page` 與 `ownerKey`，提交共同等待決定時放進請求本文（不放網址）。
  final ({String? page, String? ownerKey}) Function()? controlContext;
  final String Function()? requestIdGenerator;

  FlowSnapshot? snapshot;
  bool loading = false;
  String? error;
  bool unauthorized = false;

  /// 正在提交選擇的共同等待 ID 與選項 ID（防連點）。
  String? resolvingWaitId;
  String? resolvingOptionId;
  FlowWaitFeedback? waitFeedback;

  bool get isResolvingWait => resolvingWaitId != null;

  /// 以 `(waitId, optionId, revision)` 暫存尚未確認結果的 `requestId`，網路失敗重試沿用同一編號；換選項或版本號則另取新編號。
  final Map<(String, String, int), String> _pendingRequestIds = {};
  int _requestSeq = 0;
  final math.Random _rng = math.Random();

  bool _flowSupported;
  bool get unsupported => !_flowSupported;

  Link _link;
  Link get link => _link;

  DateTime? _lastSyncedAt;
  DateTime? get lastSyncedAt => _lastSyncedAt;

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
  Timer? _pollTimer;

  String get _requestPath => '/teams/${Uri.encodeComponent(teamId)}/flow?ended=$endedLimit';

  /// 斷線或最後一次成功同步已超過 [staleAfter]（預設 60 秒）。
  bool get isOffline => _link != Link.online;

  bool get isStale {
    final at = _lastSyncedAt;
    if (at == null) return false;
    return clock.now().difference(at) > staleAfter;
  }

  bool get isStaleOrOffline => isOffline || isStale;

  /// 斷線、資料過期或已有快照時讀取失敗（畫面停留在舊快照）均停用操作；第一步不看輸入權，連線正常且最新時定位一律可用。
  bool get actionsDisabled => isStaleOrOffline || (snapshot != null && error != null);

  /// 能力旗標變化（例如升級內核重新連線後 `/info` 帶上 `teamFlow`）。
  void setSupported(bool value) {
    if (_disposed || _flowSupported == value) return;
    _flowSupported = value;
    if (_flowSupported && _visible && snapshot == null) {
      unawaited(load());
    }
    notifyListeners();
  }

  /// 依元件持有者（[token]）登記可見狀態：任一持有者可見或直接呼叫 [setVisible] 為 true 時控制器即維持可見。
  /// 避免父層結構變動（例如打開「下面的终端」）時新元件先 `initState`、舊元件後 `dispose` 而把共用控制器誤設為不可見。
  void setVisibleFor(Object token, bool value) {
    if (_disposed) return;
    if (value) {
      _visibleOwners.add(token);
    } else {
      _visibleOwners.remove(token);
    }
    _applyVisible(_manualVisible || _visibleOwners.isNotEmpty);
  }

  /// 元件拆掉或更換控制器時撤回自己的可見登記，不影響仍掛載中的其他持有者。
  void clearVisibleFor(Object token) {
    if (_disposed) return;
    if (_visibleOwners.remove(token)) {
      _applyVisible(_manualVisible || _visibleOwners.isNotEmpty);
    }
  }

  /// 頁面可見狀態變更：離開頁面停止輪詢（若防抖或讀取中已有變動則轉為待補讀）；回到頁面時若尚未讀取、期間有推送或已過輪詢週期則補讀。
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
      _pollTimer?.cancel();
      _debounceTimer?.cancel();
      _pollTimer = null;
      _debounceTimer = null;
      return;
    }
    if (!_flowSupported) return;
    final synced = _lastSyncedAt;
    if (snapshot == null || _dirty || _pendingReload || synced == null || clock.now().difference(synced) >= poll) {
      unawaited(load());
    } else {
      _schedulePoll();
    }
  }

  /// 團隊 WebSocket 連線狀態變化：斷線立即刷新標示並停用操作；重連後立刻重取快照。
  void noteLink(Link next) {
    if (_disposed || _link == next) return;
    final wasOffline = _link != Link.online;
    _link = next;
    if (wasOffline && next == Link.online && _flowSupported) {
      if (_visible) {
        unawaited(load());
      } else {
        _dirty = true;
      }
    }
    notifyListeners();
  }

  /// 收到團隊摘要推送：修訂號或事件序號前進時以 300ms 尾端防抖觸發重取。
  void noteTeam({required int lastSeq, required int revision}) {
    if (_disposed || !_flowSupported) return;
    final first = _seenSeq == null;
    final advanced = !first && (lastSeq > _seenSeq! || revision > _seenRevision!);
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

  /// 讀取整份一致快照；舊修訂號回應直接丟棄，不覆蓋較新快照。
  Future<void> load() async {
    if (_disposed || !_flowSupported) return;
    final id = ++_issued;
    _dirty = false;
    _pendingReload = false;
    _debounceTimer?.cancel();
    loading = true;
    notifyListeners();
    try {
      final body = await api.get<Map<String, dynamic>>(_requestPath);
      if (_disposed) return;
      final next = FlowSnapshot.fromJson(body);
      if (flowSnapshotNewer(next, snapshot)) {
        snapshot = next;
      }
      _lastSyncedAt = clock.now();
      error = null;
      unauthorized = false;
    } catch (failure) {
      if (_disposed || id != _issued) return;
      // 錯誤原文（例如資料庫鎖定等後端內部原因）只寫日誌，畫面顯示固定書面語。
      debugPrint('[team-flow] load failed ($teamId): $failure');
      if (failure is ApiError) {
        if (failure.status == 401 || failure.status == 403) {
          unauthorized = true;
          error = '没有权限查看流程';
        } else if (failure.status == 404) {
          // 協議第 14 節：團隊不存在也是 404，不得當成舊核心。
          error = '团队不存在';
        } else {
          error = '读取流程失败，请稍后重试';
        }
      } else {
        error = '读取流程失败，请稍后重试';
      }
    } finally {
      if (!_disposed && id == _issued) {
        loading = false;
        if (_pendingReload && !_visible) {
          _dirty = true;
          _pendingReload = false;
        }
        _schedulePoll();
        notifyListeners();
        if (_pendingReload && _visible && _flowSupported) {
          _pendingReload = false;
          unawaited(load());
        }
      }
    }
  }

  void clearWaitFeedback() {
    if (_disposed || waitFeedback == null) return;
    waitFeedback = null;
    notifyListeners();
  }

  String _nextRequestId() {
    final custom = requestIdGenerator;
    if (custom != null) return custom();
    final ts = clock.now().millisecondsSinceEpoch;
    final seq = ++_requestSeq;
    final rand = _rng.nextInt(0x7fffffff).toRadixString(16).padLeft(8, '0');
    return 'req-$ts-$seq-$rand';
  }

  static bool _isLeaderControlDenied(ApiError failure) {
    if (failure.status != 409) return false;
    final code = failure.code;
    if (code == 'wait_conflict' || code == 'request_conflict') return false;
    if (code == 'control_denied') return true;
    final msg = failure.message;
    return msg.contains('输入权') || msg.contains('控制权') || msg.contains('切换到这台');
  }

  static ({String? state, String? resolutionLabel}) _extractConflictWait(Object? body) {
    if (body is! Map) return (state: null, resolutionLabel: null);
    final w = body['wait'];
    if (w is! Map) return (state: null, resolutionLabel: null);
    final state = w['state'] is String ? w['state'] as String : null;
    String? resLabel;
    final res = w['resolution'];
    if (res is Map && res['label'] is String) {
      final trimmed = (res['label'] as String).trim();
      if (trimmed.isNotEmpty) resLabel = trimmed;
    }
    return (state: state, resolutionLabel: resLabel);
  }

  /// 在流程頁提交共同等待的選擇（協議第 17 節：`POST /teams/{id}/waits/{wid}/resolve`）：
  /// - 送出中防連點；
  /// - 網路失敗重試時沿用同一個 `requestId`；
  /// - 回 409 狀態／版本衝突時重新讀取快照並提示已由其他設備處理；
  /// - 回 409 缺少統籌輸入權時同步呼叫 [onControlDenied] 並提示切換控制權。
  Future<bool> resolveWait(FlowWait wait, FlowWaitOption option, {ValueChanged<ApiError>? onControlDenied}) async {
    final snap = snapshot;
    if (_disposed || !_flowSupported || actionsDisabled || resolvingWaitId != null || snap == null) {
      return false;
    }
    if (!flowWaitCanResolveOnPage(snap, wait)) return false;
    final optionId = option.id;
    final revision = wait.effectiveRevision;
    final rawPath = wait.action?.path;
    if (optionId == null || optionId.isEmpty || revision == null || rawPath == null || rawPath.isEmpty) {
      return false;
    }
    final path = rawPath.startsWith('/') ? rawPath : '/$rawPath';
    final key = (wait.id, optionId, revision);
    final requestId = _pendingRequestIds.putIfAbsent(key, _nextRequestId);
    final control = controlContext?.call();
    final body = <String, Object?>{
      'optionId': optionId,
      'revision': revision,
      'requestId': requestId,
      if (control?.page != null && control!.page!.isNotEmpty) 'page': control.page,
      if (control?.ownerKey != null && control!.ownerKey!.isNotEmpty) 'ownerKey': control.ownerKey,
    };

    resolvingWaitId = wait.id;
    resolvingOptionId = optionId;
    waitFeedback = null;
    notifyListeners();

    try {
      final raw = await api.post<Object?>(path, body);
      if (_disposed) return false;
      _pendingRequestIds.removeWhere((k, _) => k.$1 == wait.id);
      var resolvedLabel = option.label;
      if (raw is Map && raw['wait'] is Map) {
        final wMap = raw['wait'] as Map;
        if (wMap['resolution'] is Map && wMap['resolution']['label'] is String) {
          final srvLabel = (wMap['resolution']['label'] as String).trim();
          if (srvLabel.isNotEmpty) resolvedLabel = srvLabel;
        }
      }
      resolvingWaitId = null;
      resolvingOptionId = null;
      waitFeedback = FlowWaitFeedback(
        message: '已选择「$resolvedLabel」，已通知统筹',
        tone: FlowWaitFeedbackTone.success,
        waitId: wait.id,
      );
      notifyListeners();
      await load();
      return true;
    } on ApiError catch (failure) {
      if (_disposed) return false;
      debugPrint('[team-flow] resolveWait failed (${wait.id}): status=${failure.status} code=${failure.code} $failure');
      resolvingWaitId = null;
      resolvingOptionId = null;

      if (failure.status == 409) {
        if (failure.code == 'wait_conflict') {
          _pendingRequestIds.removeWhere((k, _) => k.$1 == wait.id);
          final conflict = _extractConflictWait(failure.body);
          final msg = switch (conflict.state) {
            'cancelled' => '${wait.shortId} 已取消，已刷新最新状态',
            _ when conflict.resolutionLabel != null => '${wait.shortId} 已由其他设备处理（${conflict.resolutionLabel}），已刷新最新状态',
            _ => '${wait.shortId} 已由其他设备处理，已刷新最新状态',
          };
          waitFeedback = FlowWaitFeedback(message: msg, tone: FlowWaitFeedbackTone.neutral, waitId: wait.id);
          notifyListeners();
          await load();
          return false;
        }
        if (failure.code == 'request_conflict') {
          _pendingRequestIds.removeWhere((k, _) => k.$1 == wait.id);
          waitFeedback = FlowWaitFeedback(
            message: '提交内容与上次请求不一致，已刷新最新状态',
            tone: FlowWaitFeedbackTone.neutral,
            waitId: wait.id,
          );
          notifyListeners();
          await load();
          return false;
        }
        if (_isLeaderControlDenied(failure)) {
          onControlDenied?.call(failure);
          waitFeedback = FlowWaitFeedback(
            message: '当前设备未持有统筹输入权，请先切换到这台后再选择',
            tone: FlowWaitFeedbackTone.neutral,
            waitId: wait.id,
            optionId: optionId,
            needsControl: true,
          );
          notifyListeners();
          return false;
        }
        _pendingRequestIds.removeWhere((k, _) => k.$1 == wait.id);
        final msg = failure.message.contains('归档') ? '团队已归档，无法提交选择' : '${wait.shortId} 已由其他设备处理或状态已变化，已刷新最新状态';
        waitFeedback = FlowWaitFeedback(message: msg, tone: FlowWaitFeedbackTone.neutral, waitId: wait.id);
        notifyListeners();
        await load();
        return false;
      }

      if (failure.status == 401 || failure.status == 403) {
        waitFeedback = FlowWaitFeedback(message: '没有权限提交选择', tone: FlowWaitFeedbackTone.error, waitId: wait.id);
        notifyListeners();
        return false;
      }

      if (failure.status == 404) {
        _pendingRequestIds.removeWhere((k, _) => k.$1 == wait.id);
        waitFeedback = FlowWaitFeedback(
          message: '${wait.shortId} 已不存在，已刷新最新状态',
          tone: FlowWaitFeedbackTone.neutral,
          waitId: wait.id,
        );
        notifyListeners();
        await load();
        return false;
      }

      if (failure.transient) {
        // 網路或暫時性錯誤：保留 _pendingRequestIds[key]，重試時沿用同一 requestId 確保冪等。
        waitFeedback = FlowWaitFeedback(
          message: '网络异常，未能确认提交结果，请重试',
          tone: FlowWaitFeedbackTone.error,
          waitId: wait.id,
          optionId: optionId,
          canRetry: true,
        );
        notifyListeners();
        return false;
      }

      _pendingRequestIds.removeWhere((k, _) => k.$1 == wait.id);
      waitFeedback = FlowWaitFeedback(message: '提交选择失败，请刷新后重试', tone: FlowWaitFeedbackTone.error, waitId: wait.id);
      notifyListeners();
      return false;
    } catch (failure) {
      if (_disposed) return false;
      debugPrint('[team-flow] resolveWait unexpected error (${wait.id}): $failure');
      resolvingWaitId = null;
      resolvingOptionId = null;
      waitFeedback = FlowWaitFeedback(
        message: '提交选择失败，请重试',
        tone: FlowWaitFeedbackTone.error,
        waitId: wait.id,
        optionId: optionId,
        canRetry: true,
      );
      notifyListeners();
      return false;
    }
  }

  void _schedulePoll() {
    _pollTimer?.cancel();
    _pollTimer = !_visible || !_flowSupported
        ? null
        : Timer(poll, () {
            if (!_disposed && _visible && _flowSupported) unawaited(load());
          });
  }

  @override
  void dispose() {
    _disposed = true;
    _debounceTimer?.cancel();
    _pollTimer?.cancel();
    super.dispose();
  }
}
