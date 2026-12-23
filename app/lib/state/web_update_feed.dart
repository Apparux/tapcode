// Linux 獨立網頁用戶端更新狀態控制器（呼叫 `/api/v1/system/web-update/*`）：
// - 獨立管理網頁端的更新頻道、開發環境私有倉庫與權杖、版本檢查、下載進度輪詢、免重啟套用刷新與回到上一版。
// - 設定頁、設定導覽、側欄與頂欄經 [workspaceWebUpdateFeed]／[sharedWebUpdateFeed] 取得同一份；有人在看時讀一次，
//   之後每 10 分鐘再讀（後端每小時檢查一次新版本），沒人看時不讀。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../api/address.dart' show isSameWebOrigin, webCoreOriginApi;
import '../api/api.dart';
import '../logic/web_update.dart';
import '../platform/platform.dart' show isWebApp, pageUri;
import 'client_update.dart';
import 'notice_feeds.dart' show updateFeedOf;

class WebUpdateFeed extends ChangeNotifier {
  WebUpdateFeed(this.api, {this.onSummaryStale});

  /// 測試用：攔截套用完成後的頁面重新載入動作。
  @visibleForTesting
  static VoidCallback? debugOnReload;

  final Api api;

  /// 網頁端檢查、切換頻道、儲存開發設定、套用或回退完成後通知外層重讀 `/system/update/summary`，避免「全部更新」計畫過期。
  VoidCallback? onSummaryStale;

  /// 有人在看時多久再讀一次狀態（後端每小時檢查一次新版本，頁面不必讀得更勤）。
  static const refreshEvery = Duration(minutes: 10);

  WebUpdateStatus? _status;
  Future<WebUpdateStatus?>? _pendingLoad;
  var _loading = false;
  var _checking = false;
  var _applying = false;
  var _fetching = false;
  var _rollingBack = false;
  var _savingChannel = false;
  var _savingDev = false;
  var _unsupported = false;
  var _missing = false;
  String? _error;
  Timer? _pollTimer;
  Timer? _refreshTimer;
  int? _loadedAt;
  var _disposed = false;

  WebUpdateStatus? get status => _status;
  bool get loading => _loading;
  bool get checking => _checking || (_status?.checking ?? false);
  bool get applying => _applying;

  /// 「下载更新」的請求還在路上（回應前再按不會再送一次）。
  bool get fetching => _fetching;
  bool get rollingBack => _rollingBack;
  bool get savingChannel => _savingChannel;
  bool get savingDev => _savingDev;
  String? get error => _error;

  /// 這個連線不能管理網頁端更新：後端回 `direct_connection_required`（經中轉、唯讀憑據、不是直接連到這台）。
  bool get unsupported => _unsupported;

  /// 是否有可更新的網頁端新版本提示（供設定導覽徽章顯示）。
  bool get hasUpdateNotice {
    final cur = _status;
    if (cur == null || !cur.available || _unsupported) return false;
    if (cur.download.state == 'ready') return true;
    final latest = cur.latest;
    return latest != null && latest.newer && !latest.blocked && !latest.channelSwitch;
  }

  /// 不必再定時讀：這個連線不能管理、後端沒有這組接口（舊版），或這個部署不支援獨立更新網頁端。
  bool get _settled => _unsupported || _missing || (_status != null && !_status!.available);

  void _applyStatusJson(Object? json) {
    if (json is Map) {
      _status = WebUpdateStatus.fromJson(json.cast<String, dynamic>());
      _unsupported = false;
      _missing = false;
      _syncPolling();
    }
  }

  /// 記下請求失敗的原因：`direct_connection_required` 表示這個連線不能管理，404 表示後端沒有這組接口。
  void _noteError(ApiError e) {
    if (_disposed) return;
    if (e.code == 'direct_connection_required') {
      _unsupported = true;
      _error = null;
      return;
    }
    if (e.status == 404) _missing = true;
    _error = e.message;
  }

  @override
  void addListener(VoidCallback listener) {
    final first = !hasListeners;
    super.addListener(listener);
    if (first) _scheduleRefresh(onAttach: true);
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (hasListeners) return;
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  /// 有人在看時照 [refreshEvery] 排下一次讀取；剛開始看而且上次讀到已經過了這麼久（或從沒讀過）就馬上讀。
  void _scheduleRefresh({bool onAttach = false}) {
    _refreshTimer?.cancel();
    _refreshTimer = null;
    if (_disposed || !hasListeners || (_settled && _loadedAt != null)) return;
    final at = _loadedAt;
    final age = at == null ? null : clock.now().millisecondsSinceEpoch - at;
    if (onAttach && (age == null || age >= refreshEvery.inMilliseconds)) {
      // 不在聽的那一刻（畫面正在建立）通知，改到這一輪結束後讀。
      scheduleMicrotask(() {
        if (!_disposed && hasListeners) unawaited(load());
      });
      return;
    }
    final wait = age == null ? refreshEvery : refreshEvery - Duration(milliseconds: age);
    _refreshTimer = Timer(wait.isNegative ? Duration.zero : wait, () => unawaited(load()));
  }

  void _syncPolling() {
    if (_disposed) {
      _pollTimer?.cancel();
      _pollTimer = null;
      return;
    }
    final isDownloading = _status?.download.state == 'running';
    if (isDownloading) {
      _pollTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        unawaited(_pollStatus());
      });
    } else {
      _pollTimer?.cancel();
      _pollTimer = null;
    }
  }

  Future<void> _pollStatus() async {
    if (_disposed) return;
    try {
      final json = await api.get<Map<String, dynamic>>('/system/web-update');
      if (_disposed) return;
      _applyStatusJson(json);
      notifyListeners();
    } catch (_) {
      // 輪詢期間偶發網路抖動不覆寫既有進度，待下一秒繼續查詢。
    }
  }

  /// 上次讀到已經超過 [age]（或從沒讀過）才讀：打開設定頁時用，重建畫面、來回切換不再重讀。
  void refreshIfOlderThan(Duration age) {
    final at = _loadedAt;
    if (_disposed || (at != null && clock.now().millisecondsSinceEpoch - at < age.inMilliseconds)) return;
    unawaited(load());
  }

  /// 讀取 `/system/web-update` 目前狀態（同一時間只讀一次，讀完排下一次定時讀取）。
  Future<WebUpdateStatus?> load() => _pendingLoad ??= _load().whenComplete(() => _pendingLoad = null);

  Future<WebUpdateStatus?> _load() async {
    if (_disposed) return null;
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final json = await api.get<Map<String, dynamic>>('/system/web-update');
      if (_disposed) return null;
      _applyStatusJson(json);
      return _status;
    } on ApiError catch (e) {
      _noteError(e);
      return _status;
    } catch (_) {
      if (!_disposed) _error = '读取网页客户端更新状态失败';
      return _status;
    } finally {
      _loading = false;
      _loadedAt = clock.now().millisecondsSinceEpoch;
      if (!_disposed) {
        _scheduleRefresh();
        notifyListeners();
      }
    }
  }

  /// 手動檢查網頁用戶端更新（`POST /system/web-update/check`）。
  Future<WebUpdateStatus?> check({String? channel}) async {
    if (_disposed) return null;
    _checking = true;
    _error = null;
    notifyListeners();
    final path = channel != null && channel.isNotEmpty
        ? '/system/web-update/check?channel=${Uri.encodeQueryComponent(channel)}'
        : '/system/web-update/check';
    try {
      final json = await api.post<Map<String, dynamic>?>(
        path,
        channel != null && channel.isNotEmpty ? {'channel': channel} : const {},
        const Duration(seconds: 35),
      );
      if (_disposed) return null;
      if (json != null) {
        _applyStatusJson(json);
      } else {
        await load();
      }
      onSummaryStale?.call();
      return _status;
    } on ApiError catch (e) {
      _noteError(e);
      rethrow;
    } finally {
      _checking = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 切換網頁用戶端獨立更新頻道（`PUT /system/web-update/channel`）。
  Future<WebUpdateStatus?> setChannel(String channel) async {
    if (_disposed) return null;
    _savingChannel = true;
    _error = null;
    notifyListeners();
    try {
      final json = await api.put<Map<String, dynamic>?>('/system/web-update/channel', {'channel': channel});
      if (_disposed) return null;
      if (json != null) {
        _applyStatusJson(json);
      } else {
        await load();
      }
      onSummaryStale?.call();
      return _status;
    } on ApiError catch (e) {
      _noteError(e);
      rethrow;
    } finally {
      _savingChannel = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 儲存網頁用戶端獨立的「開發環境」設定（`PUT /system/web-update/dev`）。
  Future<WebUpdateStatus?> saveDevConfig({
    required bool enabled,
    required String repo,
    String? token,
    bool clearToken = false,
  }) async {
    if (_disposed) return null;
    _savingDev = true;
    _error = null;
    notifyListeners();
    try {
      final payload = <String, Object?>{
        'enabled': enabled,
        'repo': repo,
        if (token != null && token.isNotEmpty) 'token': token,
        if (clearToken) 'clearToken': true,
      };
      final json = await api.put<Map<String, dynamic>?>('/system/web-update/dev', payload);
      if (_disposed) return null;
      if (json != null) {
        _applyStatusJson(json);
      } else {
        await load();
      }
      onSummaryStale?.call();
      return _status;
    } on ApiError catch (e) {
      _noteError(e);
      rethrow;
    } finally {
      _savingDev = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 開始下載網頁用戶端更新包（`POST /system/web-update/fetch`），並在 `download.state == 'running'` 期間每秒輪詢進度。
  Future<WebUpdateStatus?> startFetch() async {
    if (_disposed || _fetching) return _status;
    _fetching = true;
    _error = null;
    notifyListeners();
    try {
      final json = await api.post<Map<String, dynamic>?>('/system/web-update/fetch');
      if (_disposed) return null;
      if (json != null) {
        _applyStatusJson(json);
      } else {
        await load();
      }
      // 若後端非同步啟動下載但首次回應仍處於剛排入，補啟輪詢一次確保不錯過進度。
      if (_status?.download.state == 'running') {
        _syncPolling();
      }
      return _status;
    } on ApiError catch (e) {
      _noteError(e);
      rethrow;
    } finally {
      _fetching = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 套用已下載的網頁用戶端更新包並立即刷新瀏覽器頁面（`POST /system/web-update/apply`，不重啟執行內核）。
  Future<void> apply({VoidCallback? reloadPage}) async {
    if (_disposed || _applying) return;
    _applying = true;
    _error = null;
    notifyListeners();
    try {
      final json = await api.post<Map<String, dynamic>?>(
        '/system/web-update/apply',
        const {},
        const Duration(seconds: 30),
      );
      if (!_disposed && json != null) {
        _applyStatusJson(json);
      }
      onSummaryStale?.call();
      (reloadPage ?? debugOnReload ?? ClientUpdate.instance.reload)();
    } on ApiError catch (e) {
      _noteError(e);
      rethrow;
    } finally {
      _applying = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 回到上一版網頁用戶端並立即刷新頁面（`POST /system/web-update/rollback`，不重啟執行內核）。
  Future<void> rollback({VoidCallback? reloadPage}) async {
    if (_disposed || _rollingBack || _applying) return;
    _rollingBack = true;
    _error = null;
    notifyListeners();
    try {
      final json = await api.post<Map<String, dynamic>?>(
        '/system/web-update/rollback',
        const {},
        const Duration(seconds: 30),
      );
      if (!_disposed && json != null) {
        _applyStatusJson(json);
      }
      onSummaryStale?.call();
      (reloadPage ?? debugOnReload ?? ClientUpdate.instance.reload)();
    } on ApiError catch (e) {
      _noteError(e);
      rethrow;
    } finally {
      _rollingBack = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    _refreshTimer?.cancel();
    _refreshTimer = null;
    super.dispose();
  }
}

/// 同一個工作區（以工作區本機那台的 [Api] 為錨）裡的網頁端更新狀態，鍵是頁面同源位址、API 路徑前綴、那台的身分與憑據。
final _shared = Expando<Map<String, WebUpdateFeed>>();

/// 提供這個頁面的執行內核的網頁端更新狀態：同一個工作區裡同一組（[origin]、[base]、[backendId]、[token]）只有一份。
///
/// [scope] 是工作區本機那台的 [Api]（`ServerSpace.api`，同一個工作區不變）；設定頁每次重建、側欄與頂欄各自取用，
/// 都拿到同一份狀態、同一條輪詢。[createApi] 只在第一次建立時呼叫，之後沿用那一個 [Api]（管理執行內核的同源請求也用它）。
WebUpdateFeed sharedWebUpdateFeed(
  Api scope, {
  required String origin,
  required String base,
  required String backendId,
  required String token,
  required Api Function() createApi,
}) {
  final feeds = _shared[scope] ??= <String, WebUpdateFeed>{};
  final feed = feeds['${origin.toLowerCase()}$base|$backendId|${token.hashCode}'] ??= WebUpdateFeed(createApi());
  feed.onSummaryStale ??= () {
    final summaryFeed = updateFeedOf(scope, backendId: backendId);
    if (summaryFeed.summary?.all != null) unawaited(summaryFeed.refresh());
  };
  return feed;
}

/// 網頁版：工作區本機那台（[workspaceApi] 是它的 `ServerSpace.api`）提供這個頁面時的網頁端更新狀態。
///
/// 不是網頁版、看不出頁面來源、那台與頁面不同源、還不知道那台的身分時回 null（頁面不管理網頁端更新，也不顯示提示）。
/// 與設定頁「版本与更新」用同一組鍵（頁面同源位址與含部署子路徑的 API 前綴），所以是同一份。
WebUpdateFeed? workspaceWebUpdateFeed(
  Api workspaceApi, {
  required String? backendId,
  bool? webAppOverride,
  Uri? pageUriOverride,
}) {
  if (!(webAppOverride ?? isWebApp)) return null;
  final id = backendId?.trim() ?? '';
  if (id.isEmpty) return null;
  final page = webCoreOriginApi(pageUriOverride ?? pageUri);
  if (page == null || !isSameWebOrigin(workspaceApi.address, page.origin)) return null;
  return sharedWebUpdateFeed(
    workspaceApi,
    origin: page.origin,
    base: page.base,
    backendId: id,
    token: workspaceApi.token,
    createApi: () => Api(page.origin, workspaceApi.token, page.base, workspaceApi.transport),
  );
}
