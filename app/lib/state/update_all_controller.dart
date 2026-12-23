// 「全部更新」的應用生命週期狀態控制器：每台伺服器共用一份（與 UpdateFeed 相同生命週期），
// 頁首卡片與側欄共同監聽；即使離開「版本与更新」頁面，摘要推送與重連事件仍驅動 sync 與自身接續。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/backend_info.dart';
import '../logic/compat.dart';
import '../logic/update.dart';
import '../logic/update_all.dart';
import '../platform/self_update.dart' show SelfUpdatePhase;
import 'client_update.dart';
import 'direct_client_updater.dart';
import 'notice_feeds.dart' show UpdateFeed;
import 'prefs.dart';
import 'self_update.dart';

String _newRequestId() {
  final rng = math.Random.secure();
  String hex(int bytes) => [for (var i = 0; i < bytes; i++) rng.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
  return '${hex(4)}-${hex(2)}-${hex(2)}-${hex(2)}-${hex(6)}';
}

/// 推算確認卡階段（照更新後的目標內核）與實際動手前（照實際正在執行的內核）各自的原生用戶端候選。
({ClientRelease? planned, ClientRelease? actual}) resolveNativeClientsForUpdateAll({
  required bool web,
  required BackendInfo? info,
  required UpdateAllPlan? plan,
  required UpdateLatest? coreLatest,
  required String ownBuild,
  required DirectClientUpdater updater,
}) {
  if (web) return (planned: null, actual: null);
  final channel = updater.effectiveChannel;
  final snap = updater.snapshotFor(channel);
  final platformKey = switch (defaultTargetPlatform) {
    TargetPlatform.macOS => 'macos',
    TargetPlatform.windows => (snap?.clients.containsKey('windowsSetup') ?? false) ? 'windowsSetup' : 'windows',
    TargetPlatform.android => 'android',
    TargetPlatform.iOS => 'ios',
    _ => null,
  };
  if (platformKey == null || snap == null) return (planned: null, actual: null);
  final top = snap.clients[platformKey];
  final older = snap.olderClients[platformKey] ?? const <ClientRelease>[];
  if (top == null) return (planned: null, actual: null);

  final actualCompat = info?.compat;
  final actualVer = info?.version;
  final actual = selectNativeClientForUpdateAll(
    candidate: top,
    olderCandidates: older,
    ownBuild: ownBuild,
    coreCompat: actualCompat,
    coreVersion: actualVer,
    forPlannedTargetCore: false,
  );

  // 確認卡照「更新後的目標執行內核」判定是否列入原生用戶端。
  final hasCorePlan = plan?.core != null;
  final targetCoreVer = hasCorePlan ? plan!.core!.to : actualVer;
  final targetCompat = hasCorePlan
      ? CoreCompat(
          coreApiLevel: plan!.core!.coreApiLevel ?? coreLatest?.coreApiLevel ?? actualCompat?.coreApiLevel ?? 1,
          minClientLevel: plan.core!.minClientLevel ?? coreLatest?.minClientLevel ?? actualCompat?.minClientLevel ?? 1,
          channel: actualCompat?.channel,
        )
      : actualCompat;
  final planned = selectNativeClientForUpdateAll(
    candidate: top,
    olderCandidates: older,
    ownBuild: ownBuild,
    coreCompat: targetCompat,
    coreVersion: targetCoreVer,
    forPlannedTargetCore: hasCorePlan,
  );

  return (planned: planned, actual: actual);
}

/// 啟動「全部更新」的回傳結果。
sealed class UpdateAllStartOutcome {
  const UpdateAllStartOutcome();
}

class UpdateAllStarted extends UpdateAllStartOutcome {
  const UpdateAllStarted(this.run);
  final UpdateAllRun run;
}

class UpdateAllNeedsReconfirm extends UpdateAllStartOutcome {
  const UpdateAllNeedsReconfirm(this.plan, this.message);
  final UpdateAllPlan? plan;
  final String message;
}

class UpdateAllStartFailed extends UpdateAllStartOutcome {
  const UpdateAllStartFailed(this.message, {this.code});
  final String message;
  final String? code;
}

/// 單一執行內核的「全部更新」控制器。
class UpdateAllController extends ChangeNotifier {
  UpdateAllController({
    required this.api,
    required this.backendKey,
    required this.prefs,
    required this.clientKind,
    required this.ownClientVersion,
    required this.ownClientBuild,
    this.refreshSummary,
    this.clientUpdate,
    this.reloadPage,
    this.selfUpdate,
    this.resolveDesktopDownload,
    this.preDownloadDesktop,
    this.applyDesktopRestart,
    this.startAndroidDownload,
    this.openIosUpdateSection,
    this.isBusy,
    this.requestIdGenerator,
  });

  final Api api;

  /// 用來在 `Prefs` 區分不同執行內核的穩定儲存鍵。
  final String backendKey;
  final Prefs prefs;
  final UpdateAllClientKind clientKind;
  final String ownClientVersion;
  final String ownClientBuild;

  /// 觸發重讀 `GET /system/update/summary` 的回呼。
  final Future<void> Function()? refreshSummary;

  /// 網頁端重新載入與「已更新到 …」標記管理器（預設使用 `ClientUpdate.instance`）。
  final ClientUpdate? clientUpdate;

  /// 測試或自訂覆寫的瀏覽器重新載入回呼；未給時由 [clientUpdate] 呼叫預設重載。
  final VoidCallback? reloadPage;

  /// 桌面端自更新控制器：供提前下載、監聽就緒後自動重啟與建置號核對。
  final SelfUpdateController? selfUpdate;

  /// 桌面端解析私有倉下載網址的回呼。
  final ClientDownloadResolver? resolveDesktopDownload;

  /// 測試或自訂覆寫：桌面提前下載回呼（未給時直接使用 [selfUpdate]）。
  final Future<void> Function(ClientRelease release)? preDownloadDesktop;

  /// 測試或自訂覆寫：桌面替換重啟回呼（未給時透過 [selfUpdate] 等就緒後自動呼叫 `applyAndRestart`）。
  final Future<void> Function(ClientRelease release)? applyDesktopRestart;

  /// Android App 內下載接點（尚未接上時不標完成，改提示前往客户端分頁手動下載）。
  final Future<void> Function(ClientRelease release)? startAndroidDownload;

  /// iPhone 在 `run` 結束後捲動或切到 iOS 更新方式卡片；可由正在顯示的頁面動態綁定。
  VoidCallback? openIosUpdateSection;

  /// 瀏覽器目前是否有未送出輸入或正在上傳檔案（統一對應 `ClientUpdate.instance.busy`）。
  final bool Function()? isBusy;

  /// 測試用自訂 requestId 產生器。
  final String Function()? requestIdGenerator;

  var _submitting = false;
  var _cancelling = false;
  var _checkingConfirm = false;
  String? _pendingRequestId;
  String? _actionError;
  UpdateAllPlan? _reconfirmPlan;
  int? _disconnectedSinceMs;
  UpdateAllFollowUpPhase _followUpPhase = UpdateAllFollowUpPhase.idle;
  String? _followUpError;
  String? _pendingReloadVersion;
  var _followUpBusy = false;
  var _disposed = false;

  /// 桌面或 Android 等待 `SelfUpdateController` 階段推進的目標版本。
  ClientRelease? _pendingSelfUpdateRelease;
  var _selfUpdateSawActive = false;
  var _listeningSelfUpdate = false;

  /// 背景事件驅動接線（由活躍的側欄／更新頁以引用計數持有；所有頁面釋放後解除監聽以避免測試殘留輪詢計時器）。
  final Set<Object> _sourceHolders = <Object>{};
  static final Object _defaultSourceHolder = Object();
  UpdateFeed? _boundFeed;
  Listenable? _boundConn;
  DirectClientUpdater? _boundUpdater;
  bool Function()? _boundIsConnected;
  BackendInfo? Function()? _boundReadInfo;
  bool _boundWeb = false;

  bool get submitting => _submitting;
  bool get cancelling => _cancelling;
  bool get checkingConfirm => _checkingConfirm;
  String? get actionError => _actionError;
  UpdateAllPlan? get reconfirmPlan => _reconfirmPlan;
  int? get disconnectedSinceMs => _disconnectedSinceMs;
  UpdateAllFollowUpPhase get followUpPhase => _followUpPhase;
  String? get followUpError => _followUpError;
  String? get dismissedRunId => prefs.updateAllDismissedRun(backendKey);

  UpdateAllInitiatedRecord? get _record => UpdateAllInitiatedRecord.fromJson(prefs.updateAllRecord(backendKey));

  /// 目前這筆 `run` 是否由本用戶端啟動（優先比對 `run.requestId`，跨頁面重開同樣有效）。
  bool isInitiatedByThisClient(UpdateAllRun? run) => run != null && (_record?.matchesRun(run) ?? false);

  /// 綁定至 `UpdateFeed` 與連線來源：後續摘要推送或連線恢復時自動呼叫 `sync`，
  /// 即使使用者已離開「版本与更新」頁面，只要側欄仍掛載便會持續運作。
  void bindSources({
    Object? holder,
    required UpdateFeed feed,
    required Listenable connection,
    required bool Function() isConnected,
    required BackendInfo? Function() readInfo,
    required DirectClientUpdater updater,
    required bool web,
    bool syncImmediately = true,
  }) {
    _sourceHolders.add(holder ?? _defaultSourceHolder);
    final sameFeed = identical(_boundFeed, feed);
    final sameConn = identical(_boundConn, connection);
    final sameUpdater = identical(_boundUpdater, updater);
    _boundIsConnected = isConnected;
    _boundReadInfo = readInfo;
    _boundWeb = web;
    if (!sameFeed) {
      _boundFeed?.removeListener(_onSourceChanged);
      _boundFeed = feed;
      feed.addListener(_onSourceChanged);
    }
    if (!sameConn) {
      _boundConn?.removeListener(_onSourceChanged);
      _boundConn = connection;
      connection.addListener(_onSourceChanged);
    }
    if (!sameUpdater) {
      _boundUpdater?.removeListener(_onSourceChanged);
      _boundUpdater = updater;
      updater.addListener(_onSourceChanged);
    }
    if (!sameFeed || !sameConn || !sameUpdater) {
      if (syncImmediately) {
        _onSourceChanged();
      } else {
        scheduleMicrotask(_onSourceChanged);
      }
    }
  }

  /// 頁面卸載時釋放持有權；當所有持有者（側欄與設定頁）皆卸載後自動解除 `UpdateFeed` 等監聽。
  void releaseSources(Object holder) {
    if (!_sourceHolders.remove(holder)) return;
    if (_sourceHolders.isNotEmpty) return;
    _detachSources();
  }

  void _detachSources() {
    _boundFeed?.removeListener(_onSourceChanged);
    _boundFeed = null;
    _boundConn?.removeListener(_onSourceChanged);
    _boundConn = null;
    _boundUpdater?.removeListener(_onSourceChanged);
    _boundUpdater = null;
  }

  void _onSourceChanged() {
    if (_disposed) return;
    final feed = _boundFeed;
    final info = _boundReadInfo?.call();
    final summary = feed?.summary;
    final all = summary?.all;
    if (info?.updateAll != true || all == null) return;
    final connected = _boundIsConnected?.call() ?? true;
    final updater = _boundUpdater ?? DirectClientUpdater.instance;
    final native = resolveNativeClientsForUpdateAll(
      web: _boundWeb,
      info: info,
      plan: all.plan,
      coreLatest: summary?.latest,
      ownBuild: ownClientBuild,
      updater: updater,
    );
    unawaited(
      sync(
        summary: all,
        connected: connected,
        nowMs: clock.now().millisecondsSinceEpoch,
        actualCompatClient: native.actual,
        hadPlannedNativeClient: native.planned != null,
        currentCoreVersion: info?.version,
      ),
    );
  }

  void _saveRecord(UpdateAllInitiatedRecord? record) {
    prefs.setUpdateAllRecord(backendKey, record?.toJson());
  }

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  /// 打開確認卡前重讀一次最新摘要，並清除上一次的操作錯誤。
  Future<void> prepareConfirm() async {
    if (_checkingConfirm) return;
    _checkingConfirm = true;
    _actionError = null;
    _reconfirmPlan = null;
    _emit();
    try {
      await (refreshSummary ?? _boundFeed?.refresh)?.call();
    } catch (_) {
      // 刷新失敗時照現有摘要顯示，不阻斷確認介面。
    } finally {
      _checkingConfirm = false;
      _emit();
    }
  }

  /// 清除暫時性的操作錯誤與重確認狀態。
  void clearActionError() {
    _actionError = null;
    _reconfirmPlan = null;
    _emit();
  }

  /// 收起已結束的結果卡片並持久化至 `Prefs`（頁首與側欄共用，重開後仍維持收起）。
  void dismissResult(String? runId) {
    if (runId != null && runId.isNotEmpty) {
      prefs.setUpdateAllDismissedRun(backendKey, runId);
    }
    if (_followUpPhase == UpdateAllFollowUpPhase.done ||
        _followUpPhase == UpdateAllFollowUpPhase.incompatibleSkipped ||
        _followUpPhase == UpdateAllFollowUpPhase.failed ||
        _followUpPhase == UpdateAllFollowUpPhase.openIos ||
        _followUpPhase == UpdateAllFollowUpPhase.manualAndroid ||
        _followUpPhase == UpdateAllFollowUpPhase.androidPermissionRequired) {
      _detachSelfUpdateListener();
      _pendingSelfUpdateRelease = null;
      _selfUpdateSawActive = false;
      _followUpPhase = UpdateAllFollowUpPhase.idle;
      _followUpError = null;
    }
    _emit();
  }

  /// 瀏覽器在「提示手動刷新」狀態下由使用者點擊刷新頁面。
  void confirmManualReload() {
    _followUpPhase = UpdateAllFollowUpPhase.reloading;
    _emit();
    _triggerWebReload();
  }

  void _triggerWebReload() {
    (clientUpdate ?? ClientUpdate.instance).reloadAfterUpdate(version: _pendingReloadVersion, reloadPage: reloadPage);
  }

  static String? _updatedVersionOfRun(UpdateAllRun run) {
    final coreVer = run.core?.state == UpdateAllItemState.succeeded ? run.core!.to.trim() : '';
    final webVer = run.web?.state == UpdateAllItemState.succeeded ? run.web!.to.trim() : '';
    if (coreVer.isNotEmpty && webVer.isNotEmpty) {
      return coreVer == webVer ? coreVer : '执行内核 $coreVer、网页客户端 $webVer';
    }
    if (coreVer.isNotEmpty) return coreVer;
    if (webVer.isNotEmpty) return webVer;
    return null;
  }

  /// 僅更新用戶端自身（伺服器端沒有 `plan`，只有本機原生用戶端有新版）。
  Future<void> startClientOnly(ClientRelease release) async {
    if (_submitting || _followUpBusy) return;
    _actionError = null;
    _followUpError = null;
    await _runNativeFollowUp(release);
  }

  /// 向後端發起 `POST /system/update/all`（帶 `requestId` 與 `confirmed`）；
  /// 桌面端若同時有相容的客戶端新版，可在 `run` 進行期間提前下載，等 `run` 結束且重連後再自動重啟。
  Future<UpdateAllStartOutcome> start({
    required UpdateAllConfirmed confirmed,
    ClientRelease? plannedNativeClient,
  }) async {
    if (_submitting) {
      return const UpdateAllStartFailed('正在提交更新请求，请稍候。', code: 'submitting');
    }
    _submitting = true;
    _actionError = null;
    _reconfirmPlan = null;
    _followUpError = null;
    final reqId = _pendingRequestId ?? (requestIdGenerator ?? _newRequestId)();
    _pendingRequestId = reqId;
    final startedAt = clock.now().millisecondsSinceEpoch;
    // 先落盤記下 requestId：即使 202 回應途中斷線，後續收到帶相同 requestId 的 summary.all.run 仍可辨識為本端發起。
    _saveRecord(
      UpdateAllInitiatedRecord(
        runId: '',
        requestId: reqId,
        startedAt: startedAt,
        wantClientFollowUp: true,
        handled: false,
        targetClientBuild: plannedNativeClient?.build,
        targetClientVersion: plannedNativeClient?.version,
      ),
    );
    _emit();

    try {
      final json = await api.post<Map<String, dynamic>>('/system/update/all', {
        'requestId': reqId,
        'confirmed': confirmed.toJson(),
      }, const Duration(seconds: 30));
      final run = UpdateAllRun.fromJson(json['run']);
      if (run == null) {
        const msg = '执行内核返回了无法识别的更新状态。';
        _actionError = msg;
        _pendingRequestId = null;
        if (_record?.requestId == reqId) _saveRecord(null);
        return const UpdateAllStartFailed(msg);
      }

      _pendingRequestId = null;
      prefs.setUpdateAllDismissedRun(backendKey, null);
      _saveRecord(
        UpdateAllInitiatedRecord(
          runId: run.id,
          requestId: run.requestId ?? reqId,
          startedAt: startedAt,
          wantClientFollowUp: true,
          handled: false,
          targetClientBuild: plannedNativeClient?.build,
          targetClientVersion: plannedNativeClient?.version,
        ),
      );

      // macOS／Windows 可在後端執行期間提前下載，不重啟，待 run 結束且重連後再自動替換並重開。
      if (plannedNativeClient != null && clientKind == UpdateAllClientKind.desktopSelfUpdate) {
        _followUpPhase = UpdateAllFollowUpPhase.preDownloading;
        _emit();
        unawaited(_preDownloadDesktopQuietly(plannedNativeClient));
      } else if (plannedNativeClient != null && clientKind != UpdateAllClientKind.web) {
        _followUpPhase = UpdateAllFollowUpPhase.waitingForRun;
      } else {
        _followUpPhase = UpdateAllFollowUpPhase.idle;
      }

      unawaited((refreshSummary ?? _boundFeed?.refresh)?.call());
      return UpdateAllStarted(run);
    } on ApiError catch (e) {
      if (e.status == 409 && e.code == 'confirmation_required') {
        final latestPlan = switch (e.body) {
          final Map body => UpdateAllPlan.fromJson(body['plan']),
          _ => null,
        };
        _pendingRequestId = null;
        if (_record?.requestId == reqId) _saveRecord(null);
        _reconfirmPlan = latestPlan;
        final msg = e.message.isNotEmpty ? e.message : '更新条件已发生变化，请重新确认。';
        _actionError = msg;
        return UpdateAllNeedsReconfirm(latestPlan, msg);
      }
      if (!e.transient) {
        _pendingRequestId = null;
        if (_record?.requestId == reqId) _saveRecord(null);
      }
      final msg = e.message.isNotEmpty ? e.message : '未能开始全部更新，请稍后重试。';
      _actionError = msg;
      return UpdateAllStartFailed(msg, code: e.code);
    } catch (_) {
      const msg = '未能开始全部更新，请检查网络连接后重试。';
      _actionError = msg;
      return const UpdateAllStartFailed(msg);
    } finally {
      _submitting = false;
      _emit();
    }
  }

  Future<void> _preDownloadDesktopQuietly(ClientRelease release) async {
    try {
      if (preDownloadDesktop != null) {
        await preDownloadDesktop!.call(release);
      } else if (selfUpdate case final self? when self.isSupported && canClientSelfUpdate(release)) {
        final st = self.state;
        final sameBuildActiveOrReady =
            (st.phase == SelfUpdatePhase.readyToRestart || st.phase.isActive) && st.build == release.build;
        if (!sameBuildActiveOrReady) {
          await self.startUpdate(release, downloadOnly: false, resolveDownload: resolveDesktopDownload);
        }
      }
      if (!_disposed && _followUpPhase == UpdateAllFollowUpPhase.preDownloading) {
        _followUpPhase = UpdateAllFollowUpPhase.waitingForRun;
        _emit();
      }
    } catch (_) {
      if (!_disposed && _followUpPhase == UpdateAllFollowUpPhase.preDownloading) {
        _followUpPhase = UpdateAllFollowUpPhase.waitingForRun;
        _emit();
      }
    }
  }

  /// 套用第一項前取消正在執行的 `run`（`POST /system/update/all/cancel`）。
  Future<bool> cancel(String runId) async {
    if (_cancelling || runId.isEmpty) return false;
    _cancelling = true;
    _actionError = null;
    _emit();
    try {
      final json = await api.post<Map<String, dynamic>>('/system/update/all/cancel', {'runId': runId});
      final returned = UpdateAllRun.fromJson(json['run']);
      // cancel 會等停下（最多約 5 秒），回來時若仍為 running，以後續 summary 為準，不提前標記已結束。
      if (returned?.state == UpdateAllRunState.cancelled) {
        if (_record != null && _record!.matchesRun(returned!)) {
          _saveRecord(_record!.markHandled());
        }
        if (_followUpPhase == UpdateAllFollowUpPhase.preDownloading ||
            _followUpPhase == UpdateAllFollowUpPhase.waitingForRun) {
          _followUpPhase = UpdateAllFollowUpPhase.idle;
        }
      }
      unawaited((refreshSummary ?? _boundFeed?.refresh)?.call());
      return true;
    } on ApiError catch (e) {
      _actionError = e.message.isNotEmpty ? e.message : '当前阶段无法取消更新。';
      return false;
    } catch (_) {
      _actionError = '取消更新失败，请检查网络连接。';
      return false;
    } finally {
      _cancelling = false;
      _emit();
    }
  }

  /// 依最新的後端摘要、連線狀態與實際內核相容性同步控制器狀態，並在條件滿足時執行一次用戶端自身接續。
  Future<void> sync({
    required UpdateAllSummary? summary,
    required bool connected,
    required int nowMs,
    ClientRelease? actualCompatClient,
    bool hadPlannedNativeClient = false,
    String? currentCoreVersion,
  }) async {
    if (_disposed) return;
    final run = summary?.run;

    // 追蹤重啟斷線重連時間：只記錄起點，絕不自行判定失敗。
    if (run != null && run.isRunning) {
      final prevDisconnected = _disconnectedSinceMs;
      if (!connected) {
        _disconnectedSinceMs ??= nowMs;
      } else {
        _disconnectedSinceMs = null;
      }
      if (_disconnectedSinceMs != prevDisconnected) _emit();
      return;
    }

    // 非執行中即清除斷線計時。
    var changed = false;
    if (_disconnectedSinceMs != null && connected) {
      _disconnectedSinceMs = null;
      changed = true;
    }

    // 只有當 run 進入結束狀態、已重新連線、且為本用戶端啟動尚未接續時，才執行一次自身接續。
    if (run == null || !run.isTerminal || !connected || _followUpBusy) {
      if (changed) _emit();
      return;
    }

    final record = _record;
    if (record == null || !record.matchesRun(run) || record.handled || !record.wantClientFollowUp) {
      if (changed) _emit();
      return;
    }

    // 取消、過期或確認變化不需要接續客戶端更新；標記已處理避免重複。
    if (run.state == UpdateAllRunState.cancelled ||
        run.state == UpdateAllRunState.expired ||
        run.isConfirmationChanged) {
      _saveRecord(record.markHandled());
      _followUpPhase = UpdateAllFollowUpPhase.idle;
      _emit();
      return;
    }

    if (clientKind == UpdateAllClientKind.web) {
      final webUpdated = run.web?.state == UpdateAllItemState.succeeded || run.state == UpdateAllRunState.succeeded;
      if (!webUpdated) {
        _saveRecord(record.markHandled());
        _emit();
        return;
      }
      // 先落盤標記 handled=true，確保重新載入或頁面重開後絕不重複刷新。
      _saveRecord(record.markHandled());
      _pendingReloadVersion = _updatedVersionOfRun(run);
      final autoReload = shouldAutoReloadWebAfterUpdateAll(
        initiatedByThisClient: true,
        busy: isBusy?.call() ?? false,
        alreadyHandledForRun: false,
      );
      if (autoReload) {
        _followUpPhase = UpdateAllFollowUpPhase.reloading;
        _emit();
        _triggerWebReload();
      } else {
        _followUpPhase = UpdateAllFollowUpPhase.promptReload;
        _emit();
      }
      return;
    }

    // 原生用戶端接續前：若 run.core 已成功，必須等 /info 重讀完成且版本已追上 run.core.to，
    // 否則此時 readInfo() 仍帶舊內核的相容等級，會誤判 incompatibleSkipped 並寫入 handled。
    final coreItem = run.core;
    if (coreItem != null && coreItem.state == UpdateAllItemState.succeeded && coreItem.to.isNotEmpty) {
      if (currentCoreVersion != null || _boundReadInfo != null) {
        final reportedVersion = currentCoreVersion ?? _boundReadInfo?.call()?.version;
        if (!updateAllCoreVersionMatches(reportedVersion, coreItem.to)) {
          if (changed) _emit();
          return;
        }
      }
    }

    // 原生用戶端（macOS / Windows / Android / iPhone）：先落盤標記 handled=true，確保重開後最多執行一次。
    final wantedClient = hadPlannedNativeClient || record.targetClientBuild != null;
    _saveRecord(record.markHandled());
    if (actualCompatClient == null) {
      if (wantedClient) {
        // 內核更新失敗或回退導致實際內核仍不相容新版用戶端：絕不更新到不相容的版本。
        _followUpPhase = UpdateAllFollowUpPhase.incompatibleSkipped;
      } else {
        _followUpPhase = UpdateAllFollowUpPhase.idle;
      }
      _emit();
      return;
    }

    await _runNativeFollowUp(actualCompatClient);
  }

  Future<void> _runNativeFollowUp(ClientRelease release) async {
    _followUpBusy = true;
    _followUpError = null;
    try {
      switch (clientKind) {
        case UpdateAllClientKind.desktopSelfUpdate:
          if (applyDesktopRestart != null) {
            _followUpPhase = UpdateAllFollowUpPhase.restarting;
            _emit();
            await applyDesktopRestart!.call(release);
            _followUpPhase = UpdateAllFollowUpPhase.done;
          } else {
            await _driveDesktopSelfUpdate(release);
          }
        case UpdateAllClientKind.android:
          if (startAndroidDownload != null) {
            _followUpPhase = UpdateAllFollowUpPhase.downloading;
            _emit();
            await startAndroidDownload!.call(release);
            _followUpPhase = UpdateAllFollowUpPhase.done;
          } else {
            await _driveAndroidSelfUpdate(release);
          }
        case UpdateAllClientKind.ios:
          _followUpPhase = UpdateAllFollowUpPhase.openIos;
          _emit();
          openIosUpdateSection?.call();
        case UpdateAllClientKind.web:
        case UpdateAllClientKind.other:
          _followUpPhase = UpdateAllFollowUpPhase.done;
      }
    } on ApiError catch (e) {
      _followUpPhase = UpdateAllFollowUpPhase.failed;
      _followUpError = e.message.isNotEmpty ? e.message : '客户端更新未能启动，请前往客户端分页手动更新。';
    } catch (_) {
      _followUpPhase = UpdateAllFollowUpPhase.failed;
      _followUpError = '客户端更新未能启动，请前往客户端分页手动更新。';
    } finally {
      _followUpBusy = false;
      _emit();
    }
  }

  /// 驅動桌面端 `SelfUpdateController`：
  /// - 核對已就緒的建置號等於 `release.build`，相符立刻 `applyAndRestart()`；
  /// - 建置號不符先 `deferRestart()` 放棄錯誤版本再下載正確版本；
  /// - 提前下載進行中且建置號相符則持續等待直到 `readyToRestart` 再自動重啟，絕不提前標完成。
  Future<void> _driveDesktopSelfUpdate(ClientRelease release) async {
    final self = selfUpdate;
    if (self == null || !self.isSupported) {
      _followUpPhase = UpdateAllFollowUpPhase.failed;
      _followUpError = '当前环境不支持自动重启更新，请前往客户端分页手动安装。';
      _emit();
      return;
    }

    _pendingSelfUpdateRelease = release;
    _selfUpdateSawActive = false;
    final st = self.state;

    if (st.phase == SelfUpdatePhase.readyToRestart) {
      if (st.build == release.build) {
        await _triggerDesktopRestart(self);
        return;
      }
      // 已就緒的建置號與實際內核相容的目標不同（例如內核回退）：先放棄已預備的新版再下載正確版本。
      await self.deferRestart();
    } else if (st.phase.isActive && st.build == release.build) {
      // 提前下載仍在進行中：直接監聽等待就緒，不重新啟動下載。
      _selfUpdateSawActive = true;
      _followUpPhase = UpdateAllFollowUpPhase.downloading;
      _attachSelfUpdateListener(self);
      _emit();
      return;
    } else if (st.phase.isActive && st.build != release.build) {
      await self.cancel();
    }

    if (!canClientSelfUpdate(release)) {
      _pendingSelfUpdateRelease = null;
      _followUpPhase = UpdateAllFollowUpPhase.failed;
      _followUpError = '新版本缺少自动更新校验信息，请前往客户端分页手动下载。';
      _emit();
      return;
    }

    _followUpPhase = UpdateAllFollowUpPhase.downloading;
    _attachSelfUpdateListener(self);
    _emit();
    await self.startUpdate(release, downloadOnly: false, resolveDownload: resolveDesktopDownload);
    if (!_disposed) {
      _handleSelfUpdateState(self);
    }
  }

  /// 驅動 Android `SelfUpdateController`：
  /// - 僅在 `run` 結束且重連後才開始下載（不在內核重啟途中彈出系統安裝視窗）；
  /// - 不支援或缺少校驗資訊時維持 `manualAndroid` 引導至客户端分頁；
  /// - `permissionRequired` 後維持監聽，讓使用者授權返回後的 `staging` 與 `failed`（含取消安裝）即時反映。
  Future<void> _driveAndroidSelfUpdate(ClientRelease release) async {
    final self = selfUpdate;
    if (self == null || !self.isSupported || !canClientSelfUpdate(release)) {
      _followUpPhase = UpdateAllFollowUpPhase.manualAndroid;
      _emit();
      return;
    }

    _pendingSelfUpdateRelease = release;
    _selfUpdateSawActive = false;
    final st = self.state;
    if (st.phase == SelfUpdatePhase.permissionRequired && st.build == release.build) {
      _selfUpdateSawActive = true;
      _followUpPhase = UpdateAllFollowUpPhase.androidPermissionRequired;
      _attachSelfUpdateListener(self);
      _emit();
      return;
    }
    if (st.phase == SelfUpdatePhase.permissionRequired || st.phase == SelfUpdatePhase.readyToRestart) {
      await self.deferRestart();
    } else if (st.phase.isActive && st.build == release.build) {
      _selfUpdateSawActive = true;
      _followUpPhase = st.phase == SelfUpdatePhase.staging
          ? UpdateAllFollowUpPhase.staging
          : UpdateAllFollowUpPhase.downloading;
      _attachSelfUpdateListener(self);
      _emit();
      return;
    } else if (st.phase.isActive && st.build != release.build) {
      await self.cancel();
    }

    _followUpPhase = UpdateAllFollowUpPhase.downloading;
    _attachSelfUpdateListener(self);
    _emit();
    await self.startUpdate(release, downloadOnly: false, resolveDownload: resolveDesktopDownload);
    if (!_disposed) {
      _handleSelfUpdateState(self);
    }
  }

  void _attachSelfUpdateListener(SelfUpdateController self) {
    if (_listeningSelfUpdate) return;
    _listeningSelfUpdate = true;
    self.addListener(_onSelfUpdateChanged);
  }

  void _detachSelfUpdateListener() {
    if (!_listeningSelfUpdate) return;
    _listeningSelfUpdate = false;
    selfUpdate?.removeListener(_onSelfUpdateChanged);
  }

  void _onSelfUpdateChanged() {
    final self = selfUpdate;
    if (_disposed || self == null) return;
    _handleSelfUpdateState(self);
  }

  void _handleSelfUpdateState(SelfUpdateController self) {
    final target = _pendingSelfUpdateRelease;
    if (target == null) return;
    final st = self.state;
    switch (st.phase) {
      case SelfUpdatePhase.permissionRequired:
        // Android 使用者前往系統設定允許後返回，原生端會接著進入 staging 與系統安裝視窗，必須繼續監聽。
        _selfUpdateSawActive = true;
        if (_followUpPhase != UpdateAllFollowUpPhase.androidPermissionRequired) {
          _followUpPhase = UpdateAllFollowUpPhase.androidPermissionRequired;
          _emit();
        }
      case SelfUpdatePhase.readyToRestart:
        _selfUpdateSawActive = true;
        if (clientKind != UpdateAllClientKind.android && st.build == target.build) {
          _detachSelfUpdateListener();
          _pendingSelfUpdateRelease = null;
          _selfUpdateSawActive = false;
          unawaited(_triggerDesktopRestart(self));
        }
      case SelfUpdatePhase.restarting:
        _detachSelfUpdateListener();
        _pendingSelfUpdateRelease = null;
        _selfUpdateSawActive = false;
        _followUpPhase = UpdateAllFollowUpPhase.restarting;
        _emit();
      case SelfUpdatePhase.failed:
        _detachSelfUpdateListener();
        _pendingSelfUpdateRelease = null;
        _selfUpdateSawActive = false;
        _followUpPhase = UpdateAllFollowUpPhase.failed;
        _followUpError = selfUpdateFailureText(st);
        _emit();
      case SelfUpdatePhase.manualRequired:
        _detachSelfUpdateListener();
        _pendingSelfUpdateRelease = null;
        _selfUpdateSawActive = false;
        _followUpPhase = UpdateAllFollowUpPhase.failed;
        _followUpError = selfUpdateManualReason(
          st.errorCode,
          fallbackMessage: st.message,
          requiredBytes: st.requiredBytes,
        );
        _emit();
      case SelfUpdatePhase.staging:
        _selfUpdateSawActive = true;
        if (clientKind == UpdateAllClientKind.android) {
          if (_followUpPhase != UpdateAllFollowUpPhase.staging) {
            _followUpPhase = UpdateAllFollowUpPhase.staging;
            _emit();
          }
        } else if (_followUpPhase != UpdateAllFollowUpPhase.downloading) {
          _followUpPhase = UpdateAllFollowUpPhase.downloading;
          _emit();
        }
      case SelfUpdatePhase.checking:
      case SelfUpdatePhase.downloading:
      case SelfUpdatePhase.verifying:
        _selfUpdateSawActive = true;
        if (_followUpPhase != UpdateAllFollowUpPhase.downloading) {
          _followUpPhase = UpdateAllFollowUpPhase.downloading;
          _emit();
        }
      case SelfUpdatePhase.idle:
        // 僅在已進入過下載／權限／準備階段後回到 idle 才停止監聽，避免 startUpdate 啟動前短暫 idle 誤收尾。
        if (_selfUpdateSawActive) {
          _detachSelfUpdateListener();
          _pendingSelfUpdateRelease = null;
          _selfUpdateSawActive = false;
          _followUpPhase = UpdateAllFollowUpPhase.idle;
          _emit();
        }
      case SelfUpdatePhase.unsupported:
        break;
    }
  }

  Future<void> _triggerDesktopRestart(SelfUpdateController self) async {
    _followUpPhase = UpdateAllFollowUpPhase.restarting;
    _emit();
    await self.applyAndRestart();
    if (_disposed) return;
    if (self.state.phase == SelfUpdatePhase.manualRequired) {
      _followUpPhase = UpdateAllFollowUpPhase.failed;
      _followUpError = selfUpdateManualReason(
        self.state.errorCode,
        fallbackMessage: self.state.message,
        requiredBytes: self.state.requiredBytes,
      );
    } else if (self.actionError case final err? when err.isNotEmpty) {
      _followUpPhase = UpdateAllFollowUpPhase.failed;
      _followUpError = err;
    }
    _emit();
  }

  /// 組合目前摘要、連線狀態與控制器本地狀態，產出純資料 [UpdateAllViewState]。
  UpdateAllViewState buildView({
    required BackendInfo? info,
    required UpdateAllSummary? summary,
    required bool connected,
    required int nowMs,
    ClientRelease? clientForPlan,
    bool isViewingOtherTarget = false,
  }) => resolveUpdateAllView(
    capabilitySupported: info?.updateAll ?? false,
    serverAll: summary,
    clientKind: clientKind,
    ownClientVersion: ownClientVersion,
    clientForPlan: clientForPlan,
    connected: connected,
    disconnectedSinceMs: _disconnectedSinceMs,
    nowMs: nowMs,
    followUpPhase: _followUpPhase,
    followUpError: _followUpError,
    isViewingOtherTarget: isViewingOtherTarget,
    dismissedRunId: dismissedRunId,
  );

  @override
  void dispose() {
    _disposed = true;
    _sourceHolders.clear();
    _detachSelfUpdateListener();
    _detachSources();
    super.dispose();
  }
}

final _updateAllControllers = Expando<UpdateAllController>();

/// 取得指定伺服器 [api] 的共用「全部更新」控制器（與 `UpdateFeed` 相同生命週期，不隨設定頁關閉而釋放）。
UpdateAllController updateAllControllerOf(
  Api api, {
  required String backendKey,
  required Prefs prefs,
  required UpdateAllClientKind clientKind,
  required String ownClientVersion,
  required String ownClientBuild,
  Future<void> Function()? refreshSummary,
  ClientUpdate? clientUpdate,
  VoidCallback? reloadPage,
  SelfUpdateController? selfUpdate,
  ClientDownloadResolver? resolveDesktopDownload,
  Future<void> Function(ClientRelease release)? startAndroidDownload,
  bool Function()? isBusy,
}) => _updateAllControllers[api] ??= UpdateAllController(
  api: api,
  backendKey: backendKey,
  prefs: prefs,
  clientKind: clientKind,
  ownClientVersion: ownClientVersion,
  ownClientBuild: ownClientBuild,
  refreshSummary: refreshSummary,
  clientUpdate: clientUpdate,
  reloadPage: reloadPage,
  selfUpdate: selfUpdate,
  resolveDesktopDownload: resolveDesktopDownload,
  startAndroidDownload: startAndroidDownload,
  isBusy: isBusy,
);
