// 團隊面板的讀取：打開時讀一次；團隊的 `lastSeq` 或 `summary.revision` 前進時 15 秒內
// 最多重讀一次（防抖）；停在面板上而沒有推送時每 60 秒重讀；面板不在畫面上時不讀（回到畫面時補讀）。重讀時保留上一份資料
// （畫面降低不透明度，不閃骨架）。回應是舊份（`stale`）時 10 秒後補讀一次。面板不新增每秒的工作。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/team_dashboard.dart';

class TeamDashboardController extends ChangeNotifier {
  TeamDashboardController({
    required this.api,
    required this.teamId,
    int? tz,
    this.debounce = const Duration(seconds: 15),
    this.poll = const Duration(seconds: 60),
    this.staleRetry = const Duration(seconds: 10),
  }) : tz = tz ?? clock.now().timeZoneOffset.inMinutes;

  final Api api;
  final String teamId;

  /// 分桶用的時區（分鐘），跟用量統計一樣照這台裝置。
  final int tz;
  final Duration debounce;
  final Duration poll;

  /// 後端回的是舊份（`stale: true`，同一個鍵 10 秒內只回舊結果）時，隔這麼久補讀一次，不等下一次推送或輪詢。連著兩次都是
  /// 舊份時不再補（由推送與輪詢接手），不會一直重讀。
  final Duration staleRetry;

  DashboardRange _range = DashboardRange.week;
  DashboardRange get range => _range;

  /// 現在看的分頁：跟統籌頁的分頁一樣記在這裡，離開統籌頁之前保留；換分頁不重讀。
  DashboardTab _tab = DashboardTab.overview;
  DashboardTab get tab => _tab;

  void setTab(DashboardTab value) {
    if (_tab == value) return;
    _tab = value;
    notifyListeners();
  }

  /// 最近一次讀到的資料；重讀、換時間窗時照舊留著。
  TeamDashboard? data;

  /// 正在讀（畫面把舊資料降到 0.6 不透明度）。
  bool loading = false;

  /// 最近一次讀取失敗的原因；成功後清掉。
  String? error;

  bool _visible = false;
  bool _manualVisible = false;
  final Set<Object> _visibleOwners = <Object>{};
  bool get visible => _visible;
  bool _dirty = false;
  bool _disposed = false;
  int _issued = 0;
  DateTime? _loadedAt;
  int? _seenSeq;
  int? _seenRevision;
  Timer? _pollTimer;
  Timer? _debounceTimer;
  Timer? _staleTimer;
  bool _staleRetried = false;

  String get _path => '/teams/${Uri.encodeComponent(teamId)}/dashboard?range=${_range.query}&tz=$tz';

  /// 依元件持有者（[token]）登記可見狀態：任一持有者可見或直接呼叫 [setVisible] 為 true 時面板即維持可見，
  /// 避免父層重構時新元件先 `initState`、舊元件後 `dispose` 把共用控制器誤設為不可見。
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

  /// 面板在不在畫面上（切到別的分頁、App 進背景時是 false）：回到畫面時沒讀過、或期間有變動、或已經超過輪詢間隔就補讀。
  void setVisible(bool value) {
    if (_disposed) return;
    _manualVisible = value;
    _applyVisible(_manualVisible || _visibleOwners.isNotEmpty);
  }

  void _applyVisible(bool value) {
    if (_disposed || _visible == value) return;
    _visible = value;
    if (!value) {
      // 等著補讀舊份的，回到畫面時照「期間有變動」補讀。
      if (_staleTimer?.isActive ?? false) _dirty = true;
      _pollTimer?.cancel();
      _debounceTimer?.cancel();
      _staleTimer?.cancel();
      _pollTimer = null;
      _debounceTimer = null;
      _staleTimer = null;
      return;
    }
    final loadedAt = _loadedAt;
    if (data == null || _dirty || loadedAt == null || clock.now().difference(loadedAt) >= poll) {
      unawaited(load());
    } else {
      _schedulePoll();
    }
  }

  /// 換時間窗：馬上重讀（舊資料留著，讀到之前照舊顯示）。
  void setRange(DashboardRange value) {
    if (_range == value) return;
    _range = value;
    _staleRetried = false;
    notifyListeners();
    unawaited(load());
  }

  /// 團隊收到推送（`TeamController` 的 `lastSeq` 或 `summary.revision`）：前進時在 [debounce] 內最多重讀一次；不在畫面上時
  /// 記下來，回到畫面時再讀。第一次只記下。
  void noteTeam({required int lastSeq, required int revision}) {
    final first = _seenSeq == null;
    final advanced = !first && (lastSeq > _seenSeq! || revision != _seenRevision);
    _seenSeq = lastSeq;
    _seenRevision = revision;
    if (!advanced) return;
    if (!_visible) {
      _dirty = true;
      return;
    }
    if (_debounceTimer?.isActive ?? false) return;
    final loadedAt = _loadedAt;
    final wait = loadedAt == null ? Duration.zero : debounce - clock.now().difference(loadedAt);
    if (wait <= Duration.zero && !loading) {
      unawaited(load());
      return;
    }
    _debounceTimer = Timer(wait > Duration.zero ? wait : debounce, () {
      if (!_disposed && _visible) unawaited(load());
    });
  }

  /// 讀一次（「刷新」也是它）；同時發出好幾次時只採用最後一次的結果。
  Future<void> load() async {
    if (_disposed) return;
    final id = ++_issued;
    _dirty = false;
    _debounceTimer?.cancel();
    _staleTimer?.cancel();
    loading = true;
    notifyListeners();
    try {
      final body = await api.get<Map<String, dynamic>>(_path);
      if (_disposed || id != _issued) return;
      final next = TeamDashboard.fromJson(body);
      data = next;
      error = null;
      if (next.stale && !_staleRetried && _visible) {
        _staleRetried = true;
        _staleTimer = Timer(staleRetry, () {
          if (!_disposed && _visible) unawaited(load());
        });
      } else if (!next.stale) {
        _staleRetried = false;
      }
    } catch (failure) {
      if (_disposed || id != _issued) return;
      error = failure is ApiError && failure.message.isNotEmpty ? failure.message : '读取面板失败，请稍后重试';
    } finally {
      if (!_disposed && id == _issued) {
        loading = false;
        _loadedAt = clock.now();
        _schedulePoll();
        notifyListeners();
      }
    }
  }

  void _schedulePoll() {
    _pollTimer?.cancel();
    _pollTimer = !_visible
        ? null
        : Timer(poll, () {
            if (!_disposed && _visible) unawaited(load());
          });
  }

  @override
  void dispose() {
    _disposed = true;
    _pollTimer?.cancel();
    _debounceTimer?.cancel();
    _staleTimer?.cancel();
    super.dispose();
  }
}
