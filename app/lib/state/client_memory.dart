// 本客戶端記憶體治理中心：啟動時限制引擎位圖與 Skia GPU 資源池上限，集中探測已掛載會話與全域快取佔用，
// 並在系統發出記憶體壓力（didHaveMemoryPressure）或使用者點擊「释放客户端缓存」時一鍵釋放非必要快取。
import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/painting.dart' show PaintingBinding;
import 'package:flutter/services.dart' show SystemChannels;

import '../api/events.dart' show Link;
import '../logic/machine.dart' show ClientMemoryKind, ClientUsage;
import '../pages/history_list.dart' show clearHistoryCache, historyCacheCount;
import '../pages/search_sheet.dart' show clearSearchCache, searchCacheCount;
import '../pages/session/chat_images.dart' show chatThumbCacheStats, clearChatThumbCache;
import '../pages/session/files_panel.dart' show clearFilesListingCache, filesListingCacheStats;
import '../pages/usage_sheet.dart' show clearUsageReportCache;
import '../platform/client_usage.dart' show createClientUsageSampler;
import '../plugins/code_highlight/highlight.dart' show clearHighlightCache, highlightCacheStats;
import '../plugins/lang_convert/load.dart' show ZhTwLoader, ZhTwState;
import 'workspace.dart' show Workspace;

/// 同時保持掛載（Offstage 保活）的會話畫面數量上限；電腦版頁籤列仍保留最多 8 個頁籤。
const mountedSessionLimit = 3;

const mobileImageCacheMaxCount = 140;
const desktopImageCacheMaxCount = 220;
const mobileImageCacheMaxBytes = 28 * 1024 * 1024;
const desktopImageCacheMaxBytes = 48 * 1024 * 1024;
const mobileSkiaCacheMaxBytes = 48 * 1024 * 1024;
const desktopSkiaCacheMaxBytes = 96 * 1024 * 1024;

bool _isMobilePlatform(TargetPlatform platform) =>
    platform == TargetPlatform.iOS || platform == TargetPlatform.android;

/// 啟動時設定 Flutter 解碼位圖快取與 Skia 離屏紋理資源池上限，避免高解析度螢幕長期囤積離屏快取。
void configureClientMemoryLimits({TargetPlatform? platform}) {
  final mobile = _isMobilePlatform(platform ?? defaultTargetPlatform);
  final imageCache = PaintingBinding.instance.imageCache;
  imageCache.maximumSize = mobile ? mobileImageCacheMaxCount : desktopImageCacheMaxCount;
  imageCache.maximumSizeBytes = mobile ? mobileImageCacheMaxBytes : desktopImageCacheMaxBytes;

  if (!kIsWeb) {
    final skiaCap = mobile ? mobileSkiaCacheMaxBytes : desktopSkiaCacheMaxBytes;
    ClientMemoryRegistry.instance._configuredSkiaLimitBytes = skiaCap;
    try {
      SystemChannels.skia
          .invokeMethod<void>('Skia.setResourceCacheMaxBytes', skiaCap)
          .catchError((Object _) {});
    } catch (_) {}
  }
}

/// 單一已掛載 [SessionScreen] 向記憶體治理中心提供的即時探針與背景收斂入口。
abstract interface class ClientSessionMemoryProbe {
  String get title;
  String get agent;
  bool get current;
  bool get terminalShown;
  int get terminalLines;
  int get terminalMaxLines;
  int get terminalParagraphs;
  int get transcriptEvents;
  int get transcriptItems;
  int get uploadedCount;
  int get uploadedBytes;
  bool get webViewMounted;
  bool get shellMounted;

  /// 將背景分頁降回精簡資源狀態（釋放多餘終端行、排版段落與已送出的上傳暫存）。
  void trimBackground();
}

/// 單一掛載會話的即時資源快照。
class ClientSessionMemorySnapshot {
  const ClientSessionMemorySnapshot({
    required this.id,
    required this.title,
    required this.agent,
    required this.current,
    required this.terminalShown,
    required this.terminalLines,
    required this.terminalMaxLines,
    required this.terminalParagraphs,
    required this.transcriptEvents,
    required this.transcriptItems,
    required this.uploadedCount,
    required this.uploadedBytes,
    required this.webViewMounted,
    required this.shellMounted,
  });

  final String id;
  final String title;
  final String agent;
  final bool current;
  final bool terminalShown;
  final int terminalLines;
  final int terminalMaxLines;
  final int terminalParagraphs;
  final int transcriptEvents;
  final int transcriptItems;
  final int uploadedCount;
  final int uploadedBytes;
  final bool webViewMounted;
  final bool shellMounted;
}

/// 本客戶端整體程序記憶體與內部模組快取的即時快照。
class ClientMemorySnapshot {
  const ClientMemorySnapshot({
    required this.usage,
    required this.imageCacheCount,
    required this.imageCacheMaxCount,
    required this.imageCacheBytes,
    required this.imageCacheMaxBytes,
    required this.imageCacheLiveCount,
    required this.skiaCacheLimitBytes,
    required this.sessions,
    required this.totalTerminalLines,
    required this.totalTerminalParagraphs,
    required this.totalTranscriptEvents,
    required this.totalTranscriptItems,
    required this.totalUploadedBytes,
    required this.activeWebViews,
    required this.activeShells,
    required this.chatThumbCount,
    required this.chatThumbBytes,
    required this.filesCacheEntries,
    required this.filesCachePaths,
    required this.highlightEntries,
    required this.highlightChars,
    required this.highlightLoadedLanguages,
    required this.searchCacheEntries,
    required this.historyCacheEntries,
    required this.zhTwState,
    required this.zhTwLoaded,
    required this.connectedSpaces,
    required this.totalSessions,
    required this.mountedCount,
    required this.mountedTabIds,
    required this.openTabCount,
  });

  final ClientUsage usage;

  double? get privateMemory => usage.privateMemory;
  double? get memory => usage.memory;
  double? get peakMemory => usage.peakMemory;
  ClientMemoryKind get memoryKind => usage.memoryKind;

  final int imageCacheCount;
  final int imageCacheMaxCount;
  final int imageCacheBytes;
  final int imageCacheMaxBytes;
  final int imageCacheLiveCount;
  final int? skiaCacheLimitBytes;

  final List<ClientSessionMemorySnapshot> sessions;
  final int totalTerminalLines;
  final int totalTerminalParagraphs;
  final int totalTranscriptEvents;
  final int totalTranscriptItems;
  final int totalUploadedBytes;
  final int activeWebViews;
  final int activeShells;

  final int chatThumbCount;
  final int chatThumbBytes;
  final int filesCacheEntries;
  final int filesCachePaths;
  final int highlightEntries;
  final int highlightChars;
  final int highlightLoadedLanguages;
  final int searchCacheEntries;
  final int historyCacheEntries;
  final ZhTwState zhTwState;
  final bool zhTwLoaded;

  final int connectedSpaces;
  final int totalSessions;
  final int mountedCount;
  final List<String> mountedTabIds;
  final int openTabCount;
}

class ClientMemoryRegistry {
  ClientMemoryRegistry._();

  static final ClientMemoryRegistry instance = ClientMemoryRegistry._();

  final _sessions = <String, ClientSessionMemoryProbe>{};
  Workspace? _workspace;
  int Function()? _openTabs;
  int Function()? _mountedIds;
  List<String> Function()? _mountedTabIds;
  int? _configuredSkiaLimitBytes;
  var _pressureHandling = false;

  void registerSession(String id, ClientSessionMemoryProbe probe) {
    _sessions[id] = probe;
  }

  void unregisterSession(String id, ClientSessionMemoryProbe probe) {
    if (identical(_sessions[id], probe)) {
      _sessions.remove(id);
    }
  }

  void attachWorkspace(
    Workspace workspace, {
    required int Function() openTabs,
    required int Function() mountedIds,
    List<String> Function()? mountedTabIds,
  }) {
    _workspace = workspace;
    _openTabs = openTabs;
    _mountedIds = mountedIds;
    _mountedTabIds = mountedTabIds;
  }

  void detachWorkspace(Workspace workspace) {
    if (identical(_workspace, workspace)) {
      _workspace = null;
      _openTabs = null;
      _mountedIds = null;
      _mountedTabIds = null;
    }
  }

  /// 收集目前程序記憶體、引擎位圖快取、已掛載會話與各全域快取的完整快照。
  ClientMemorySnapshot collectSnapshot({ClientUsage? usage}) {
    final resolvedUsage = usage ?? createClientUsageSampler().sample();
    final imageCache = PaintingBinding.instance.imageCache;
    final skiaCap = kIsWeb
        ? null
        : (_configuredSkiaLimitBytes ??
              (_isMobilePlatform(defaultTargetPlatform) ? mobileSkiaCacheMaxBytes : desktopSkiaCacheMaxBytes));

    final sessionSnapshots = <ClientSessionMemorySnapshot>[];
    var totalTerminalLines = 0;
    var totalTerminalParagraphs = 0;
    var totalTranscriptEvents = 0;
    var totalTranscriptItems = 0;
    var totalUploadedBytes = 0;
    var activeWebViews = 0;
    var activeShells = 0;

    for (final entry in _sessions.entries) {
      final probe = entry.value;
      final item = ClientSessionMemorySnapshot(
        id: entry.key,
        title: probe.title,
        agent: probe.agent,
        current: probe.current,
        terminalShown: probe.terminalShown,
        terminalLines: probe.terminalLines,
        terminalMaxLines: probe.terminalMaxLines,
        terminalParagraphs: probe.terminalParagraphs,
        transcriptEvents: probe.transcriptEvents,
        transcriptItems: probe.transcriptItems,
        uploadedCount: probe.uploadedCount,
        uploadedBytes: probe.uploadedBytes,
        webViewMounted: probe.webViewMounted,
        shellMounted: probe.shellMounted,
      );
      sessionSnapshots.add(item);
      totalTerminalLines += item.terminalLines;
      totalTerminalParagraphs += item.terminalParagraphs;
      totalTranscriptEvents += item.transcriptEvents;
      totalTranscriptItems += item.transcriptItems;
      totalUploadedBytes += item.uploadedBytes;
      if (item.webViewMounted) activeWebViews++;
      if (item.shellMounted) activeShells++;
    }
    // 當前分頁排最前，其餘維持掛載順序。
    sessionSnapshots.sort((a, b) => (b.current ? 1 : 0).compareTo(a.current ? 1 : 0));

    final thumbs = chatThumbCacheStats();
    final files = filesListingCacheStats();
    final highlights = highlightCacheStats();
    final searches = searchCacheCount();
    final histories = historyCacheCount();
    final zhState = ZhTwLoader.shared.state;

    final ws = _workspace;
    final connectedSpaces = ws == null ? 0 : ws.spaces.where((space) => space.link == Link.online).length;
    final totalSessions = ws?.sessions.length ?? _sessions.length;
    final mountedIds = _mountedTabIds?.call() ?? _sessions.keys.toList(growable: false);
    final mountedCount = _mountedIds?.call() ?? _sessions.length;
    final openTabCount = _openTabs?.call() ?? 0;

    return ClientMemorySnapshot(
      usage: resolvedUsage,
      imageCacheCount: imageCache.currentSize,
      imageCacheMaxCount: imageCache.maximumSize,
      imageCacheBytes: imageCache.currentSizeBytes,
      imageCacheMaxBytes: imageCache.maximumSizeBytes,
      imageCacheLiveCount: imageCache.liveImageCount,
      skiaCacheLimitBytes: skiaCap,
      sessions: List<ClientSessionMemorySnapshot>.unmodifiable(sessionSnapshots),
      totalTerminalLines: totalTerminalLines,
      totalTerminalParagraphs: totalTerminalParagraphs,
      totalTranscriptEvents: totalTranscriptEvents,
      totalTranscriptItems: totalTranscriptItems,
      totalUploadedBytes: totalUploadedBytes,
      activeWebViews: activeWebViews,
      activeShells: activeShells,
      chatThumbCount: thumbs.count,
      chatThumbBytes: thumbs.bytes,
      filesCacheEntries: files.entries,
      filesCachePaths: files.paths,
      highlightEntries: highlights.entries,
      highlightChars: highlights.chars,
      highlightLoadedLanguages: highlights.loadedLanguages,
      searchCacheEntries: searches,
      historyCacheEntries: histories,
      zhTwState: zhState,
      zhTwLoaded: zhState == ZhTwState.ready,
      connectedSpaces: connectedSpaces,
      totalSessions: totalSessions,
      mountedCount: mountedCount,
      mountedTabIds: List<String>.unmodifiable(mountedIds),
      openTabCount: openTabCount,
    );
  }

  /// 釋放引擎解碼位圖（保留畫面上正在繪製的 liveImage 以免閃白）、全域快取與背景會話暫存，傳回估算釋放的快取位元組數。
  int releaseCaches({bool trimBackgroundSessions = true}) {
    final imageCache = PaintingBinding.instance.imageCache;
    var releasedBytes = imageCache.currentSizeBytes + chatThumbCacheStats().bytes;
    // 只清 imageCache.clear()，不呼叫 clearLiveImages()，避免畫面上正在顯示的圖片瞬間變空閃爍。
    imageCache.clear();
    clearChatThumbCache();
    clearFilesListingCache();
    clearHighlightCache();
    clearSearchCache();
    clearHistoryCache();
    clearUsageReportCache();

    if (trimBackgroundSessions) {
      for (final probe in [..._sessions.values]) {
        if (!probe.current) {
          final beforeUploadBytes = probe.uploadedBytes;
          probe.trimBackground();
          final diff = beforeUploadBytes - probe.uploadedBytes;
          if (diff > 0) releasedBytes += diff;
        }
      }
    }
    return releasedBytes;
  }

  /// 系統通知記憶體壓力時呼叫，同一微任務內自動去重。
  void handleMemoryPressure() {
    if (_pressureHandling) return;
    _pressureHandling = true;
    scheduleMicrotask(() => _pressureHandling = false);
    releaseCaches();
  }
}
