// 團隊流程頁「按时间」時間線的狀態控制器（GET /api/v1/teams/{id}/timeline?from=<毫秒>&to=<毫秒>）：
// - 僅可見時讀取，不定時讀取：團隊推送有變動、重新連線、畫面重新可見時才讀。停著不動時每分鐘只通知畫面照現在時刻重算
//   （「已进行 12 分钟」與「现在」線），不為了時間發請求；
// - 收到團隊推送（revision／lastSeq 前進）採 300ms 尾端防抖合併重取，讀取中又有變動則讀完後再補一次；
// - 斷線，或有變動要讀、超過 60 秒仍沒有結果時標示未同步，重連立即補讀；讀取失敗保留舊快照不清空畫面；
// - 舊內核判斷一律看 `/info` 的 `capabilities.teamTimeline`，不以 404 猜測。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../api/events.dart' show Link;
import '../logic/team_timeline.dart';

class TeamTimelineController extends ChangeNotifier {
  TeamTimelineController({
    required this.api,
    required this.teamId,
    bool supported = true,
    Link initialLink = Link.online,
    TimelineRange initialRange = TimelineRange.hours24,
    this.debounce = const Duration(milliseconds: 300),
    this.minAutoInterval = const Duration(seconds: 5),
    this.tick = const Duration(seconds: 60),
    this.staleAfter = const Duration(seconds: 60),
  }) : _timelineSupported = supported,
       _link = initialLink,
       _range = initialRange;

  final Api api;
  final String teamId;
  final Duration debounce;

  /// 自動重讀之間的最小間隔（團隊忙碌時避免每 300ms 連續拉取，尾端仍會補讀最後一次）；手動刷新／換範圍／重連不受限。
  final Duration minAutoInterval;

  /// 畫面可見時多久照現在時刻重算一次（只在本地算，不讀取）。
  final Duration tick;

  /// 一次讀取超過這段時間還沒有結果，畫面就標示尚未同步；離開畫面超過這段時間再回來，重讀一次。
  final Duration staleAfter;

  TimelineSnapshot? snapshot;
  bool loading = false;
  String? error;
  bool unauthorized = false;

  bool _timelineSupported;
  bool get supported => _timelineSupported;
  bool get unsupported => !_timelineSupported;

  TimelineRange _range;
  TimelineRange get range => _range;

  Link _link;
  Link get link => _link;

  DateTime? _lastSyncedAt;
  DateTime? get lastSyncedAt => _lastSyncedAt;
  DateTime? _lastAutoLoadAt;

  /// 從何時開始等一次讀取的結果；讀到之後是 null。
  DateTime? _waitingSince;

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

  /// 畫面用的現在時刻：快照的 `asOf` 加上收到之後本地經過的時間；本機的時鐘比執行內核快時用本機的。
  int get nowMs {
    final now = clock.now();
    final at = _lastSyncedAt;
    final snap = snapshot;
    if (snap == null || at == null) return now.millisecondsSinceEpoch;
    final elapsed = now.difference(at).inMilliseconds;
    return math.max(now.millisecondsSinceEpoch, snap.asOf + math.max(0, elapsed));
  }

  String _requestPath(int fromMs, int toMs) => '/teams/${Uri.encodeComponent(teamId)}/timeline?from=$fromMs&to=$toMs';

  /// 能力旗標變化（例如升級內核重新連線後 `/info` 帶上 `teamTimeline`）。
  void setSupported(bool value) {
    if (_disposed || _timelineSupported == value) return;
    _timelineSupported = value;
    if (_timelineSupported && _visible && snapshot == null) {
      unawaited(load());
    }
    notifyListeners();
  }

  /// 切換查詢時間範圍並立即重新讀取。
  void setRange(TimelineRange next) {
    if (_disposed || _range == next) return;
    _range = next;
    _dirty = true;
    notifyListeners();
    if (_visible && _timelineSupported) {
      unawaited(load());
    }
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
    if (_visible == value) return;
    _visible = value;
    if (!_visible) {
      _tickTimer?.cancel();
      _tickTimer = null;
      _waitingSince = null;
      if (_debounceTimer != null || loading) {
        _debounceTimer?.cancel();
        _debounceTimer = null;
        _dirty = true;
      }
      return;
    }
    _tickTimer?.cancel();
    _tickTimer = Timer.periodic(tick, (_) {
      // 斷線時停在最後同步的時刻：不知道那項工作是否還在進行。
      if (_disposed || !_visible || !_timelineSupported || isOffline) return;
      if (error != null && !unauthorized && !loading) {
        // 上一次讀取失敗：之後不一定還有推送來觸發，這裡重試。
        unawaited(load());
      } else if (snapshot != null) {
        notifyListeners();
      }
    });
    if (!_timelineSupported) return;
    final stale = _lastSyncedAt != null && clock.now().difference(_lastSyncedAt!) >= staleAfter;
    if (snapshot == null || _dirty || stale) {
      _dirty = false;
      unawaited(load());
    }
  }

  void noteLink(Link next) {
    if (_disposed || _link == next) return;
    final wasOffline = _link != Link.online;
    _link = next;
    notifyListeners();
    if (wasOffline && next == Link.online) {
      if (_visible && _timelineSupported) {
        unawaited(load());
      } else {
        _dirty = true;
      }
    }
  }

  void noteTeam({int? lastSeq, int? revision}) {
    if (_disposed) return;
    var advanced = false;
    if (lastSeq != null && (_seenSeq == null || lastSeq > _seenSeq!)) {
      _seenSeq = lastSeq;
      advanced = true;
    }
    if (revision != null && (_seenRevision == null || revision > _seenRevision!)) {
      _seenRevision = revision;
      advanced = true;
    }
    if (!advanced) return;
    if (!_timelineSupported) {
      _dirty = true;
      return;
    }
    if (!_visible) {
      _dirty = true;
      return;
    }
    if (loading) {
      _pendingReload = true;
      return;
    }
    _scheduleAutoReload();
  }

  void _scheduleAutoReload() {
    var delay = debounce;
    if (_lastAutoLoadAt != null) {
      final elapsed = clock.now().difference(_lastAutoLoadAt!);
      final remaining = minAutoInterval - elapsed;
      if (remaining > delay) delay = remaining;
    }
    _debounceTimer?.cancel();
    _debounceTimer = Timer(delay, () {
      _debounceTimer = null;
      if (_disposed || !_visible || !_timelineSupported) return;
      _lastAutoLoadAt = clock.now();
      unawaited(load());
    });
  }

  Future<void> load({int? customFromMs, int? customToMs}) async {
    if (_disposed || !_timelineSupported) return;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _pendingReload = false;
    _dirty = false;

    final toMs = customToMs ?? clock.now().millisecondsSinceEpoch;
    final fromMs = customFromMs ?? (toMs - _range.durationMs);
    final seq = ++_issued;
    _waitingSince ??= clock.now();
    loading = true;
    notifyListeners();

    try {
      final raw = await api.get<Map<String, dynamic>>(_requestPath(fromMs, toMs));
      if (_disposed || seq != _issued) return;
      final next = TimelineSnapshot.fromJson(raw);
      snapshot = next;
      error = null;
      unauthorized = false;
      _lastSyncedAt = clock.now();
      _waitingSince = null;
      if (_seenSeq == null || next.lastSeq > _seenSeq!) _seenSeq = next.lastSeq;
      if (_seenRevision == null || next.revision > _seenRevision!) _seenRevision = next.revision;
    } on ApiError catch (err) {
      if (_disposed || seq != _issued) return;
      if (err.status == 401 || err.status == 403) {
        unauthorized = true;
      }
      error = err.message;
    } catch (err) {
      if (_disposed || seq != _issued) return;
      error = '$err';
    } finally {
      if (!_disposed && seq == _issued) {
        loading = false;
        notifyListeners();
        if (_pendingReload && _visible && _timelineSupported) {
          _pendingReload = false;
          _scheduleAutoReload();
        }
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _tickTimer?.cancel();
    _tickTimer = null;
    _visibleOwners.clear();
    super.dispose();
  }
}
