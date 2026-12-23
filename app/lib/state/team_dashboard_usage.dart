// 團隊面板 Token 與花費的讀取：獨立於主面板 `TeamDashboardController`，
// 打開時與切換時間窗時讀一次（5 分鐘內沿用快取）、使用者點「重新统计」時帶 refresh=1 重讀，不跟著 `lastSeq` 重讀；
// 命中快取時亦遞增序號，避免進行中的舊時間窗請求回應覆蓋目前畫面。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/team_dashboard.dart';
import '../logic/team_dashboard_blocks.dart';

class TeamDashboardUsageController extends ChangeNotifier {
  TeamDashboardUsageController({
    required this.api,
    required this.teamId,
    required this.tz,
    required DashboardRange initialRange,
    this.cacheTtl = const Duration(minutes: 5),
  }) : _range = initialRange;

  final Api api;
  final String teamId;
  final int tz;
  final Duration cacheTtl;

  DashboardRange _range;
  DashboardRange get range => _range;

  DashboardUsageReport? data;
  bool loading = false;
  String? error;

  final _cache = <DashboardRange, ({DashboardUsageReport report, DateTime at})>{};
  bool _disposed = false;
  int _issued = 0;

  String _pathOf(DashboardRange target, {bool refresh = false}) =>
      '/teams/${Uri.encodeComponent(teamId)}/dashboard/usage?range=${target.query}&tz=$tz${refresh ? '&refresh=1' : ''}';

  /// 換時間窗：5 分鐘內有快取就立即採用並使進行中的舊請求失效；[fetch] 為 false 時僅記下目標時間窗而不發請求
  /// （供面板藏起時同步時間窗，待下次可見時再觸發讀取）。
  void setRange(DashboardRange next, {bool fetch = true}) {
    if (_range == next) return;
    _range = next;
    final cached = _cache[next];
    if (cached != null && clock.now().difference(cached.at) < cacheTtl) {
      ++_issued;
      data = cached.report;
      error = null;
      loading = false;
      notifyListeners();
      return;
    }
    if (fetch) {
      unawaited(load());
    } else {
      ++_issued;
      if (loading) {
        loading = false;
        notifyListeners();
      }
    }
  }

  /// 讀取用量：[force] 為 true 時帶 `refresh=1` 略過前後端 5 分鐘快取（「重新统计」「重试」）。
  Future<void> load({bool force = false}) async {
    if (_disposed) return;
    final target = _range;
    if (!force) {
      final cached = _cache[target];
      if (cached != null && clock.now().difference(cached.at) < cacheTtl) {
        ++_issued;
        data = cached.report;
        error = null;
        loading = false;
        notifyListeners();
        return;
      }
    }
    final id = ++_issued;
    loading = true;
    error = null;
    notifyListeners();
    try {
      final body = await api.get<Map<String, dynamic>>(_pathOf(target, refresh: force));
      if (_disposed) return;
      final report = DashboardUsageReport.fromJson(body);
      _cache[target] = (report: report, at: clock.now());
      if (id != _issued || target != _range) return;
      data = report;
      error = null;
    } catch (failure) {
      if (_disposed || id != _issued || target != _range) return;
      error = failure is ApiError && failure.message.isNotEmpty ? failure.message : '统计用量失败，请稍后重试';
    } finally {
      if (!_disposed && id == _issued && target == _range) {
        loading = false;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
