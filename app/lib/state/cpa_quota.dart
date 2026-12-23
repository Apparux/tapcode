// 按 (Api, agentId) 共享的 CPA 帳號池額度狀態，讓狀態列、彈窗、右側詳情與設定頁共用同一份快取與手動刷新。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../api/models.dart' show Json;
import '../logic/cpa_quota.dart';
import '../logic/limit_resets.dart';
import '../plugins/host.dart' show cpaQuotaPlugin;

/// 同一台伺服器的每個 Agent 各自一份（跟著 Api 實例存活）。
final _stores = Expando<Map<String, CpaQuotaStore>>();

CpaQuotaStore cpaQuotaStoreOf(Api api, String agent) {
  final map = _stores[api] ??= <String, CpaQuotaStore>{};
  return map.putIfAbsent(agent, () => CpaQuotaStore(api: api, agent: agent));
}

class CpaQuotaStore extends ChangeNotifier {
  CpaQuotaStore({required this.api, required this.agent});

  final Api api;
  final String agent;

  CpaPoolSnapshot? snapshot;
  var loading = false;
  var refreshing = false;
  String? error;
  bool _attempted = false;
  Future<void>? _pending;

  String get _basePath => '/agents/${Uri.encodeComponent(agent)}/cpa';

  /// 讀取帳號池額度（預設僅讀取服務端持久化的上次手動查詢快照；僅 `refresh: true` 才請求 CPA）。
  Future<void> load({bool refresh = false, bool force = false}) {
    if (!force && !cpaQuotaPlugin.value) return Future.value();
    if (_pending != null) return _pending!;
    if (!refresh && _attempted) return Future.value();
    _attempted = true;
    final task = _fetch(refresh: refresh);
    _pending = task;
    return task;
  }

  Future<void> _fetch({required bool refresh}) async {
    final prev = snapshot;
    if (prev == null || (refresh && !prev.hasFetched)) {
      loading = true;
    } else {
      refreshing = true;
    }
    error = null;
    notifyListeners();
    try {
      final path = refresh ? '$_basePath/quota?refresh=1' : '$_basePath/quota';
      final json = await api.get<Json>(path, wait: const Duration(seconds: 25));
      final next = CpaPoolSnapshot.fromJson(json);
      if (next.error != null && next.accounts.isEmpty && prev != null && prev.hasFetched) {
        // 手動刷新遇網路或認證失敗時保留上次持久化快照，同時顯示錯誤提示。
        error = next.error;
      } else {
        snapshot = next;
        error = next.error;
      }
    } on Object catch (failure) {
      error = failure is ApiError ? failure.message : '$failure';
    } finally {
      loading = false;
      refreshing = false;
      _pending = null;
      notifyListeners();
    }
  }

  /// 設定保存或清除後清除本地狀態並同步服務端持久化狀態（不自動向 CPA 發起網路請求）。
  Future<void> invalidateAndReload({bool force = false}) {
    _attempted = false;
    snapshot = null;
    error = null;
    notifyListeners();
    return load(refresh: false, force: force);
  }

  void _patchAccountResets(String authIndex, Resets resets) {
    final cur = snapshot;
    if (cur == null) return;
    final nextAccounts = [
      for (final acc in cur.accounts) acc.id == authIndex ? acc.copyWith(resetCredits: resets) : acc,
    ];
    snapshot = CpaPoolSnapshot(
      configured: cur.configured,
      enabled: cur.enabled,
      url: cur.url,
      provider: cur.provider,
      fetchedAt: cur.fetchedAt,
      cached: cur.cached,
      summary: cur.summary,
      accounts: nextAccounts,
      error: cur.error,
    );
    notifyListeners();
  }

  /// 按需查詢指定 CPA 帳號的最新重置卡清單。
  Future<Resets> fetchAccountResets(String authIndex) async {
    final json = await api.get<Json>(
      '$_basePath/resets?authIndex=${Uri.encodeQueryComponent(authIndex)}',
      wait: const Duration(seconds: 25),
    );
    final resets = Resets.fromJson(json);
    _patchAccountResets(authIndex, resets);
    return resets;
  }

  /// 核銷指定 CPA 帳號的一張重置卡；成功重置後自動強制刷新帳號池額度。
  Future<CpaUseResetResult> useAccountReset(String authIndex, {String? creditId}) async {
    final body = <String, Object?>{
      'authIndex': authIndex,
      if (creditId != null && creditId.isNotEmpty) 'creditId': creditId,
    };
    final json = await api.post<Json>('$_basePath/resets/use', body, const Duration(seconds: 30));
    final result = CpaUseResetResult.fromJson(json);
    if (result.resets != null) {
      _patchAccountResets(authIndex, result.resets!);
    }
    if (result.outcome == ResetOutcome.reset) {
      unawaited(load(refresh: true, force: true));
    }
    return result;
  }
}
