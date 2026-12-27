// 團隊流程頁「按时间」時間線的狀態控制器（GET /api/v1/teams/{id}/timeline?from=<毫秒>&to=<毫秒>）：
// - 比照 TeamFlowController 生命週期：僅可見時讀取與輪詢，不可見時暫停；
// - 收到團隊推送（revision／lastSeq 前進）採 300ms 尾端防抖合併重取，讀取中又有變動則讀完後再補一次；
// - 斷線或超過 60 秒未成功同步標示未同步狀態，重連立即補讀；讀取失敗保留舊快照不清空畫面；
// - 舊內核判斷一律看 `/info` 的 `capabilities.teamTimeline`，不以 404 猜測。
import 'dart:async';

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
    this.poll = const Duration(seconds: 60),
    this.staleAfter = const Duration(seconds: 60),
  }) : _timelineSupported = supported,
       _link = initialLink,
       _range = initialRange;

  final Api api;
  final String teamId;
  final Duration debounce;

  /// 自動重讀之間的最小間隔（團隊忙碌時避免每 300ms 連續拉取，尾端仍會補讀最後一次）；手動刷新／換範圍／重連不受限。
  final Duration minAutoInterval;
  final Duration poll;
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

  bool get isOffline => _link != Link.online;

  bool get isStale {
    final at = _lastSyncedAt;
    if (at == null) return false;
    return clock.now().difference(at) > staleAfter;
  }

  bool get isStaleOrOffline => isOffline || isStale;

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
      _pollTimer?.cancel();
      _pollTimer = null;
      if (_debounceTimer != null || loading) {
        _debounceTimer?.cancel();
        _debounceTimer = null;
        _dirty = true;
      }
      return;
    }
    _startPoll();
    if (!_timelineSupported) return;
    final stale = _lastSyncedAt != null && clock.now().difference(_lastSyncedAt!) >= poll;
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

  void _startPoll() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(poll, (_) {
      if (_disposed || !_visible || !_timelineSupported || loading) return;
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
    _pollTimer?.cancel();
    _pollTimer = null;
    _visibleOwners.clear();
    super.dispose();
  }
}
