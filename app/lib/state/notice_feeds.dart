// 會話欄底部兩行提示要的資料（網頁端 UpdateNotice.tsx 的 useUpdateSummary、ParserPage.tsx 的 useParserBriefs）：本機的更新
// 摘要（`/system/update/summary`）與對話解析的摘要（`/parsers`）。同一個 [Api] 一份，有人在看（有聽的）時才定時去讀：
// 更新摘要平常每分鐘、下載時每秒、換版本時（或這台按了、還在等它做完）每 2 秒；對話解析每 10 分鐘。開始聽的時候上次讀到
// 超過 30 秒就馬上重讀（網頁端的 staleTime）。讀不到時沿用上次的（後端重啟的那幾秒照舊寫「正在更新」）。
// 原生用戶端（iOS、macOS、Android、Windows 版）的新版本也照同一份摘要（latest.clients，跟著那台的更新頻道），見 [UpdateFeed.client]。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/backend_info.dart' show BackendInfo;
import '../logic/compat.dart';
import '../logic/settings_nav.dart' show ParserBrief;
import '../logic/update.dart';
import '../platform/platform.dart' show isWebApp;
import 'service_manager.dart';

/// 這個 App 在 Release 上的附件屬於哪個平台（後端 latest.clients 的鍵）：iOS、macOS、Android、Windows 版。網頁版部署後
/// 自己換新版（state/client_update.dart），Linux 沒有獨立發佈，傳回 null。
String? nativeClientPlatform() => isWebApp
    ? null
    : switch (defaultTargetPlatform) {
        TargetPlatform.iOS => 'ios',
        TargetPlatform.macOS => 'macos',
        TargetPlatform.android => 'android',
        TargetPlatform.windows => 'windows',
        _ => null,
      };

/// 測試換掉這個 App 的建置號。
@visibleForTesting
String? debugClientBuild;

/// 測試換掉這個 App 的對外版本。
@visibleForTesting
String? debugClientVersion;

/// 這個 App 編進去的建置號（app/build-ipa.sh、build-macos.sh、build-apk.sh 與 Windows 發佈工作流傳的 TAP_CODE_CLIENT_BUILD；自己建的是空的）。
String get ownClientBuild => debugClientBuild ?? const String.fromEnvironment('TAP_CODE_CLIENT_BUILD');

/// 這個 App 編進去的對外版本（`TAP_CODE_CLIENT_VERSION`，例如 `pre-0.1.3`、`0.1` 或本機開發的 `0.1.0`）。
String get ownClientVersion => debugClientVersion ?? const String.fromEnvironment('TAP_CODE_CLIENT_VERSION');

/// 這個客戶端的版本（帶頻道，例如「开发版 0.0.15」）：設定「版本与更新」與會話欄的版本號用同一份。網頁版沒有編進版本時
/// 改用執行內核回報的網頁版版本（[info]）。
String ownClientVersionText(BackendInfo? info, {required bool web}) {
  final served = info?.webVersion?.trim() ?? '';
  final own = ownClientVersion;
  final version = web && (own.isEmpty || own == '0.1.0') && served.isNotEmpty ? served : own;
  return clientChannelVersion(version, channel: ownClientChannel(version: version));
}

/// 有人聽時定時讀一次的資料；支援事件連線推送時停用定時輪詢。
abstract class _Polled extends ChangeNotifier {
  _Polled(this.api);

  final Api api;
  Timer? _timer;
  int _at = 0;
  Future<void>? _loading;
  var _wsMode = false;
  var _disposed = false;

  /// 是否已由事件連線接管更新（啟用後不再定時發起 HTTP 輪詢）。
  bool get wsMode => _wsMode;

  /// 切換是否由事件連線推送；啟用後立即取消待執行的輪詢計時器。
  void setWsMode(bool enabled) {
    if (_wsMode == enabled) return;
    _wsMode = enabled;
    if (enabled) {
      _timer?.cancel();
      _timer = null;
    } else if (hasListeners) {
      _schedule();
    }
  }

  /// 標記剛收到事件連線推送，切換為推送模式並重設新鮮時間。
  void _markPushed() {
    _wsMode = true;
    _timer?.cancel();
    _timer = null;
    _at = clock.now().millisecondsSinceEpoch;
  }

  /// 下次多久之後再讀（照現在讀到的）。
  Duration get interval;

  /// 讀一次、換上新的資料（丟出時沿用上次的）。
  Future<void> fetch();

  @override
  void addListener(VoidCallback listener) {
    final first = !hasListeners;
    super.addListener(listener);
    if (!first || _wsMode) return;
    final age = clock.now().millisecondsSinceEpoch - _at;
    if (_at == 0 || age > 30000) {
      unawaited(refresh());
    } else {
      _schedule();
    }
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (hasListeners) return;
    _timer?.cancel();
    _timer = null;
  }

  /// 現在就讀（同一時間只讀一次），讀完照 [interval] 排下一次（WS 模式不排下一次）。
  Future<void> refresh() => _loading ??= _refresh().whenComplete(() => _loading = null);

  Future<void> _refresh() async {
    _timer?.cancel();
    try {
      await fetch();
      _at = clock.now().millisecondsSinceEpoch;
    } catch (_) {
      // 讀不到（後端正在重啟、斷線）：沿用上次的，照常再讀。
    }
    _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = !_wsMode && hasListeners ? Timer(interval, () => unawaited(refresh())) : null;
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}

/// 按了換版本這麼久還沒做完就不再等（網頁端 update.ts 的 APPLY_LIMIT）。
const _applyLimit = 15 * 60 * 1000;

/// 本機的更新摘要與這台按的換版本。
class UpdateFeed extends _Polled {
  UpdateFeed(super.api, {this.backendId});
  final String? backendId;
  late final manager = RemoteServiceManager(api, direct: true, backendId: backendId);

  /// 上次讀到的摘要；還沒讀到是 null。
  UpdateSummary? summary;

  /// 最近一次摘要中的已安裝版本號（用於比對是否已切換至新版本）。
  String? installedVersion;

  var _devProbed = false;
  UpdateDevConfig? _backfilledDev;

  Applying? _applying;

  /// 這台按的、還在等的換版本；沒有時是 null。
  Applying? get applying {
    final mine = _applying;
    return mine != null && clock.now().millisecondsSinceEpoch - mine.at < _applyLimit ? mine : null;
  }

  @override
  Duration get interval {
    if ((summary?.all?.run?.isRunning ?? false) || (summary?.job?.running ?? false) || applying != null) {
      return const Duration(seconds: 2);
    }
    return summary?.download.state == 'running' ? const Duration(seconds: 1) : const Duration(minutes: 1);
  }

  UpdateSummary _withBackfilledDev(UpdateSummary incoming) {
    if (incoming.hasDevField) {
      _backfilledDev = null;
      return incoming;
    }
    final fallback = _backfilledDev;
    if (fallback == null) return incoming;
    return (
      available: incoming.available,
      channel: incoming.channel,
      dev: fallback,
      hasDevField: true,
      channels: incoming.channels,
      latest: incoming.latest,
      download: incoming.download,
      job: incoming.job,
      migrate: incoming.migrate,
      all: incoming.all,
    );
  }

  @override
  Future<void> fetch() async {
    summary = _withBackfilledDev(await manager.readSummary());
    // 這台按的那一次做完了：不再寫「正在更新」，照新的摘要寫（網頁端成功時重新載入頁面；App 不是那台給的頁面，不必）。
    final job = summary!.job;
    if (job != null && !job.running && ownJob(applying, job)) _applying = null;
    if (!_disposed) notifyListeners();
  }

  /// 套用事件連線推送的更新摘要並通知監聽者。
  void applyPush(Map<String, dynamic> json) {
    if (_disposed) return;
    _markPushed();
    final version = json['version'];
    if (version is String) installedVersion = version;
    summary = _withBackfilledDev(manager.syncSummary(json));
    final job = summary!.job;
    if (job != null && !job.running && ownJob(applying, job)) _applying = null;
    notifyListeners();
  }

  /// 這一行寫什麼。
  NoticeState notice(int now) => noticeOf(summary, now, applying);

  /// 綜合伺服器摘要、伺服器頻道與本機快取提示，判斷是否解鎖「开发版」頻道（消除首幀等待摘要或連接舊版內核時的延遲跳出）。
  bool isDevUnlocked({bool? cachedHint, String? coreChannel, String? savedClientChannel}) {
    final cur = summary;
    if (cur?.dev != null) return cur!.dev!.isUnlocked;
    if (cur?.channel == 'dev' || normalizeChannel(coreChannel) == 'dev') return true;
    if (cachedHint != null) return cachedHint;
    return ownClientChannel(version: ownClientVersion) == 'dev' || normalizeChannel(savedClientChannel) == 'dev';
  }

  /// 這台說的原生用戶端升級或跨頻道切換提案（含不相容回退與跨頻道切回；可指定獨立的用戶端目標頻道）。
  ClientOffer? clientOffer({
    bool isServerIncompatible = false,
    String? targetChannel,
    bool? cachedDevUnlocked,
    String? coreChannel,
  }) {
    final cur = summary;
    final devUnlocked = isDevUnlocked(
      cachedHint: cachedDevUnlocked,
      coreChannel: coreChannel,
      savedClientChannel: targetChannel,
    );
    final ownCh = ownClientChannel(version: ownClientVersion);
    var desired = normalizeChannel(targetChannel) ?? ownCh;
    if (desired == 'dev' && !devUnlocked && cur?.dev != null) {
      desired = 'preview';
    }
    final latestForClient = desired != null
        ? (cur?.channels[desired]?.latest ??
              (cur?.channel == desired || cur?.channels.isEmpty == true ? cur?.latest : null))
        : cur?.latest;
    return offerClientRelease(
      latest: latestForClient,
      platform: nativeClientPlatform(),
      ownBuild: ownClientBuild,
      ownChannel: ownCh,
      ownVersion: ownClientVersion,
      serverChannel: desired ?? cur?.latest?.sourceChannel,
      isServerIncompatible: isServerIncompatible,
    );
  }

  /// 將「设置 → 执行内核」剛讀到或剛更新的完整 [UpdateStatus] 同步寫入摘要快取（不另發 HTTP 請求、不啟動輪詢計時器）。
  /// `/system/update` 不含 `all`，保留目前摘要既有的 `all` 避免「全部更新」卡片與側欄消失。
  void syncFromStatus(UpdateStatus status) {
    if (_disposed) return;
    if (status.installed.version case final ver? when ver.isNotEmpty) {
      installedVersion = ver;
    }
    summary = updateSummaryFromStatus(status, existingAll: summary?.all);
    notifyListeners();
  }

  /// 連接較早版本的執行內核（`/system/update/summary` 尚未包含 `dev` 欄位）時，於打開「设置 → 客户端」後補讀一次完整更新狀態。
  Future<void> ensureDevConfigLoaded() async {
    if (_disposed || _devProbed) return;
    if (_loading case final pending?) {
      try {
        await pending;
      } catch (_) {}
    }
    if (_disposed || _devProbed || (summary?.hasDevField ?? false)) return;
    _devProbed = true;
    try {
      final json = await api.get<Map<String, dynamic>>('/system/update');
      if (_disposed) return;
      final cur = summary;
      if (cur != null && cur.hasDevField) return;
      final dev = UpdateDevConfig.fromJson(json['dev']);
      if (dev == null) return;
      _backfilledDev = dev;
      summary = cur == null
          ? manager.syncSummary(json)
          : (
              available: cur.available,
              channel: cur.channel,
              dev: dev,
              hasDevField: true,
              channels: cur.channels,
              latest: cur.latest,
              download: cur.download,
              job: cur.job,
              migrate: cur.migrate,
              all: cur.all,
            );
      notifyListeners();
    } catch (_) {}
  }

  /// 在不改變執行內核自身更新頻道的前提下，查詢指定頻道的發佈版本並刷新摘要快取。
  Future<void> checkChannel(String channel) async {
    final json = await api.post<Map<String, dynamic>>(
      '/system/update/check?channel=${Uri.encodeQueryComponent(channel)}',
    );
    if (_disposed) return;
    final prevAll = summary?.all;
    final synced = manager.syncSummary(json);
    summary = synced.all != null || prevAll == null
        ? synced
        : (
            available: synced.available,
            channel: synced.channel,
            dev: synced.dev,
            hasDevField: synced.hasDevField,
            channels: synced.channels,
            latest: synced.latest,
            download: synced.download,
            job: synced.job,
            migrate: synced.migrate,
            all: prevAll,
          );
    notifyListeners();
    if (prevAll != null) unawaited(refresh());
  }

  /// 這台說的、比這個 App 新的原生用戶端：設定鍵上的小點照它亮起（相容的跨頻道差異預設不點亮紅點，以免打擾）。
  ClientRelease? get client {
    final offer = clientOffer();
    if (offer == null || !offer.highlightAsNotice) return null;
    if (offer.blockedByCurrentCore && offer.fallback != null) return offer.fallback;
    return offer.release;
  }

  /// 按了換版本（套用、回到上一版）：做完之前一直寫「正在更新」，讀得比較勤。
  void markApplying(String kind) {
    _applying = (at: clock.now().millisecondsSinceEpoch, kind: kind, before: summary?.job?.startedAt);
    notifyListeners();
    _schedule();
  }

  /// 換版本沒開始成：不再寫「正在更新」，照實寫。
  void cancelApplying() {
    _applying = null;
    notifyListeners();
  }

  /// 按了下載：先寫成下載中，下一次讀到的換成真實狀態。
  void markDownloading(String version, int size) {
    final current = summary;
    if (current == null) return;
    summary = (
      available: current.available,
      channel: current.channel,
      dev: current.dev,
      hasDevField: current.hasDevField,
      channels: current.channels,
      latest: current.latest,
      download: UpdateDownload(state: 'running', version: version, total: size),
      job: current.job,
      migrate: current.migrate,
      all: current.all,
    );
    notifyListeners();
    _schedule();
  }
}

/// 本機各 CLI 對話解析的摘要（第一個有未識別種類的 CLI 提示在會話欄底部）。
class ParserFeed extends _Polled {
  ParserFeed(super.api);

  /// 上次讀到的；還沒讀到是 null。
  List<ParserBrief>? briefs;

  @override
  Duration get interval => const Duration(minutes: 10);

  List<ParserBrief> _parseBriefs(List<dynamic> list) => [
    for (final item in list)
      if (item is Map)
        (
          agent: item['agent'] as String? ?? '',
          version: (item['version'] as num?)?.toInt() ?? 0,
          at: (item['at'] as num?)?.toInt(),
          unknown: [
            for (final kind in item['unknown'] as List? ?? const [])
              if (kind is Map) kind['name'] as String? ?? '',
          ],
        ),
  ];

  @override
  Future<void> fetch() async {
    final list = await api.get<List<dynamic>>('/parsers');
    briefs = _parseBriefs(list);
    if (!_disposed) notifyListeners();
  }

  /// 套用事件連線推送的解析器摘要並通知監聽者。
  void applyPush(List<dynamic> list) {
    if (_disposed) return;
    _markPushed();
    briefs = _parseBriefs(list);
    notifyListeners();
  }
}

final _updates = Expando<UpdateFeed>();
final _parsers = Expando<ParserFeed>();

/// 那一台的更新摘要（同一個 [Api] 一份）。
UpdateFeed updateFeedOf(Api api, {required String backendId}) =>
    _updates[api] ??= UpdateFeed(api, backendId: backendId);

/// 那一台的對話解析摘要（同一個 [Api] 一份；設定裡體檢、核對之後叫 [ParserFeed.refresh]）。
ParserFeed parserFeedOf(Api api) => _parsers[api] ??= ParserFeed(api);
