// 會話對話紀錄尾部快照快取與意圖預取（0ms 切換會話）：
// - 以 LRU 保留最近看過或預取過的 12 個會話完整最新頁快照（總事件數上限 2,500 筆、單筆上限 1,000 筆），
//   不裁切單頁前段事件，確保 start、cursor、more、roundsBefore 與往前翻頁（loadOlder）100% 數學一致。
// - 以 Expando 為每個 ServerSpace 實例分配唯一弱參照代號搭配會話 ID 作為快取鍵：真實工作區內分頁驅逐與預取完全共享，
//   單元測試各自建立的假 ServerSpace 互不串狀態，也不阻礙已釋放 ServerSpace 的垃圾回收。
// - 支援滑鼠懸停／按下時的意圖預取（prefetch）：自動略過無對話紀錄的終端會話（如 shell）、12 秒內新鮮快照不重複請求、
//   背景預取併發上限為 1，且與 TranscriptFeed 首次讀取共用同一條在途 Future（consumeOrFetch）實現零重複 HTTP GET。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../logic/agent_kinds.dart' show hasTranscript;
import '../logic/transcript.dart';
import '../logic/turn_rail.dart' show HeldOutline;
import 'workspace.dart';

class TranscriptSnapshot {
  TranscriptSnapshot({
    required this.agentSessionId,
    required this.parser,
    required this.start,
    required this.cursor,
    required this.more,
    required this.roundsBefore,
    required this.defaults,
    required this.cliStatus,
    required this.cliStatusAt,
    required Map<String, dynamic>? statusLine,
    required List<TranscriptEvent> events,
    this.contentCursor,
    this.outline,
    DateTime? cachedAt,
  }) : statusLine = statusLine == null ? null : Map<String, dynamic>.unmodifiable(statusLine),
       events = List<TranscriptEvent>.unmodifiable(events),
       cachedAt = cachedAt ?? clock.now();

  final String agentSessionId;
  final int? parser;
  final int start;
  final int cursor;
  final bool more;
  final int? roundsBefore;
  final CliStatus? defaults;
  final String? cliStatus;
  final int? cliStatusAt;
  final Map<String, dynamic>? statusLine;
  final List<TranscriptEvent> events;
  final int? contentCursor;
  final HeldOutline? outline;
  final DateTime cachedAt;

  TranscriptSnapshot copyWith({
    CliStatus? defaults,
    String? cliStatus,
    int? cliStatusAt,
    Map<String, dynamic>? statusLine,
    bool? more,
    int? roundsBefore,
    HeldOutline? outline,
    DateTime? cachedAt,
  }) => TranscriptSnapshot(
    agentSessionId: agentSessionId,
    parser: parser,
    start: start,
    cursor: cursor,
    more: more ?? this.more,
    roundsBefore: roundsBefore ?? this.roundsBefore,
    defaults: defaults ?? this.defaults,
    cliStatus: cliStatus ?? this.cliStatus,
    cliStatusAt: cliStatusAt ?? this.cliStatusAt,
    statusLine: statusLine ?? this.statusLine,
    events: events,
    contentCursor: contentCursor,
    outline: outline ?? this.outline,
    cachedAt: cachedAt ?? clock.now(),
  );
}

typedef _CacheKey = (int spaceToken, String serverId, String sessionId);

class _CacheEntry {
  _CacheEntry({required this.snapshot, this.unconsumedPrefetchJson});

  TranscriptSnapshot snapshot;
  Map<String, dynamic>? unconsumedPrefetchJson;
}

class _InFlightFetch {
  _InFlightFetch({required this.raw, required this.safe, this.consumedByFeed = false});

  final Future<Map<String, dynamic>> raw;
  final Future<Map<String, dynamic>?> safe;
  bool consumedByFeed;
}

class TranscriptSnapshotCache {
  TranscriptSnapshotCache({
    this.maxEntries = 12,
    this.maxTotalEvents = 2500,
    this.maxEventsPerEntry = 1000,
    this.freshTtl = const Duration(seconds: 12),
    this.maxConcurrentPrefetches = 1,
  });

  static final TranscriptSnapshotCache shared = TranscriptSnapshotCache();

  static final Expando<int> _spaceTokens = Expando<int>('TranscriptSnapshotCache.space');
  static int _nextSpaceToken = 0;

  static int _tokenOf(ServerSpace space) => _spaceTokens[space] ??= ++_nextSpaceToken;

  static String _serverIdOf(ServerSpace space) {
    final group = space.group;
    if (group != null && group.isNotEmpty) return group;
    if (space.server.id.isNotEmpty) return space.server.id;
    return '${space.api.address}${space.api.base}';
  }

  static _CacheKey _keyOf(ServerSpace space, String sessionId) => (_tokenOf(space), _serverIdOf(space), sessionId);

  final int maxEntries;
  final int maxTotalEvents;
  final int maxEventsPerEntry;
  final Duration freshTtl;
  final int maxConcurrentPrefetches;

  final _entries = <_CacheKey, _CacheEntry>{};
  final _inFlight = <_CacheKey, _InFlightFetch>{};
  final _liveFeeds = <_CacheKey, int>{};
  int _totalEvents = 0;
  int _activePrefetches = 0;
  int _clearEpoch = 0;

  int get entryCount => _entries.length;
  int get totalEvents => _totalEvents;

  @visibleForTesting
  int get activePrefetches => _activePrefetches;

  /// 登記某個會話的 [TranscriptFeed] 已掛載並持續跟隨即時更新。
  void noteFeedOpened(ServerSpace space, String sessionId) {
    if (sessionId.isEmpty) return;
    final key = _keyOf(space, sessionId);
    _liveFeeds[key] = (_liveFeeds[key] ?? 0) + 1;
  }

  /// 取消登記已關閉的 [TranscriptFeed]。
  void noteFeedClosed(ServerSpace space, String sessionId) {
    if (sessionId.isEmpty) return;
    final key = _keyOf(space, sessionId);
    final next = (_liveFeeds[key] ?? 0) - 1;
    if (next > 0) {
      _liveFeeds[key] = next;
    } else {
      _liveFeeds.remove(key);
    }
  }

  /// 該會話目前是否有已打開且持續接收更新的 [TranscriptFeed]。
  bool isLive(ServerSpace space, String sessionId) =>
      sessionId.isNotEmpty && (_liveFeeds[_keyOf(space, sessionId)] ?? 0) > 0;

  static bool _isOlderPrefetch(TranscriptSnapshot existing, TranscriptSnapshot incoming) {
    if (existing.agentSessionId != incoming.agentSessionId) {
      return false;
    }
    if (existing.parser != incoming.parser) {
      final oldParser = existing.parser;
      final newParser = incoming.parser;
      return oldParser != null && (newParser == null || newParser < oldParser);
    }
    return incoming.cursor < existing.cursor;
  }

  /// 讀取指定會話的尾部快照並將其升為最近使用（LRU 尾端）；未命中時回傳 null。
  TranscriptSnapshot? get(ServerSpace space, String sessionId) {
    if (sessionId.isEmpty) return null;
    final key = _keyOf(space, sessionId);
    final entry = _entries.remove(key);
    if (entry == null) return null;
    _entries[key] = entry;
    return entry.snapshot;
  }

  /// 寫入或更新指定會話的完整頁面快照，並依條目上限與總事件數上限驅逐最久未使用的快照。
  void put(
    ServerSpace space,
    String sessionId,
    TranscriptSnapshot snapshot, {
    Map<String, dynamic>? unconsumedPrefetchJson,
    bool fromPrefetch = false,
  }) {
    if (sessionId.isEmpty) return;
    final key = _keyOf(space, sessionId);
    if (fromPrefetch) {
      if (isLive(space, sessionId)) return;
      final existing = _entries[key];
      if (existing != null && _isOlderPrefetch(existing.snapshot, snapshot)) {
        return;
      }
    } else {
      if (_inFlight[key] case final inflight? when !inflight.consumedByFeed) {
        _inFlight.remove(key);
      }
    }
    final count = snapshot.events.length;
    if (count > maxEventsPerEntry || count > maxTotalEvents) {
      // 最新快照超出快取容量上限時一律移除舊快照，確保重新打開時不會先顯示比上次看過更舊的內容或舊狀態。
      _removeEntry(key);
      return;
    }
    final previous = _entries.remove(key);
    if (previous != null) {
      _totalEvents -= previous.snapshot.events.length;
    }
    _entries[key] = _CacheEntry(snapshot: snapshot, unconsumedPrefetchJson: unconsumedPrefetchJson);
    _totalEvents += count;
    _trimToLimits();
  }

  void _trimToLimits() {
    while (_entries.isNotEmpty && (_entries.length > maxEntries || _totalEvents > maxTotalEvents)) {
      _removeEntry(_entries.keys.first);
    }
  }

  void _removeEntry(_CacheKey key) {
    final removed = _entries.remove(key);
    if (removed != null) {
      _totalEvents -= removed.snapshot.events.length;
      if (_totalEvents < 0) _totalEvents = 0;
    }
  }

  bool _supportsTranscript(ServerSpace space, String sessionId, String? agent) {
    if (agent != null) return hasTranscript(agent);
    for (final item in space.sessions) {
      if (item.id == sessionId) return hasTranscript(item.agent);
    }
    return true;
  }

  /// 意圖預取（滑鼠懸停 80ms 或按下瞬間呼叫）：
  /// - 自動略過 shell 等無對話紀錄的會話；
  /// - 同會話已有在途請求時直接共用，不重複發送；
  /// - 快取內已有 12 秒內的新鮮快照時直接略過；
  /// - 限制背景同時預取數上限（預設 1），快速滑過側欄時不產生請求風暴。
  Future<Map<String, dynamic>?> prefetch(ServerSpace space, String sessionId, {String? agent}) {
    if (sessionId.isEmpty || isLive(space, sessionId) || !_supportsTranscript(space, sessionId, agent)) {
      return Future<Map<String, dynamic>?>.value(null);
    }
    final key = _keyOf(space, sessionId);
    if (_inFlight[key] case final existing?) {
      return existing.safe;
    }
    final cached = _entries[key];
    if (cached != null && clock.now().difference(cached.snapshot.cachedAt) < freshTtl) {
      return Future<Map<String, dynamic>?>.value(null);
    }
    if (_activePrefetches >= maxConcurrentPrefetches) {
      return Future<Map<String, dynamic>?>.value(null);
    }

    final epoch = _clearEpoch;
    _activePrefetches++;
    final path = '/sessions/${Uri.encodeComponent(sessionId)}/transcript';
    late final _InFlightFetch record;
    final raw = space.api.get<Map<String, dynamic>>(path);
    final safe = raw.then<Map<String, dynamic>?>((json) {
      if (epoch == _clearEpoch && !record.consumedByFeed) {
        _storePrefetchedJson(space, sessionId, json);
      }
      return json;
    }, onError: (Object _) => null);
    record = _InFlightFetch(raw: raw, safe: safe);
    _inFlight[key] = record;
    unawaited(
      safe.whenComplete(() {
        if (epoch == _clearEpoch) {
          if (_activePrefetches > 0) _activePrefetches--;
          if (identical(_inFlight[key], record)) _inFlight.remove(key);
        }
      }),
    );
    return safe;
  }

  /// 供 [TranscriptFeed] 首次讀取最新頁使用：
  /// - 若預取請求正在途中，直接接手同一個 Future，零重複請求；
  /// - 若預取剛完成且尚未被消費（仍在 [freshTtl] 內），直接交出該次預取回應；
  /// - 否則發起 [fetch] 並登記在途狀態，讓緊隨其後的預取也能去重。
  Future<Map<String, dynamic>> consumeOrFetch(
    ServerSpace space,
    String sessionId,
    Future<Map<String, dynamic>> Function() fetch,
  ) {
    final key = _keyOf(space, sessionId);
    if (_inFlight[key] case final inflight?) {
      inflight.consumedByFeed = true;
      return inflight.raw;
    }
    final cached = _entries[key];
    if (cached != null &&
        cached.unconsumedPrefetchJson != null &&
        clock.now().difference(cached.snapshot.cachedAt) < freshTtl) {
      final json = cached.unconsumedPrefetchJson!;
      cached.unconsumedPrefetchJson = null;
      return Future<Map<String, dynamic>>.value(json);
    }

    final epoch = _clearEpoch;
    late final _InFlightFetch record;
    final raw = fetch();
    final safe = raw.then<Map<String, dynamic>?>((json) => json, onError: (Object _) => null);
    record = _InFlightFetch(raw: raw, safe: safe, consumedByFeed: true);
    _inFlight[key] = record;
    unawaited(
      safe.whenComplete(() {
        if (epoch == _clearEpoch && identical(_inFlight[key], record)) {
          _inFlight.remove(key);
        }
      }),
    );
    return raw;
  }

  void _storePrefetchedJson(ServerSpace space, String sessionId, Map<String, dynamic> json) {
    final page = TranscriptPage.fromJson(json);
    final bound = page.available || (page.reason == 'missing' && (page.agentSessionId ?? '').isNotEmpty);
    if (!bound) return;
    final key = _keyOf(space, sessionId);
    final previousOutline = _entries[key]?.snapshot.outline;
    final line = json['statusLine'];
    put(
      space,
      sessionId,
      TranscriptSnapshot(
        agentSessionId: page.agentSessionId ?? '',
        parser: page.parser,
        start: page.start,
        cursor: page.cursor,
        more: page.more,
        roundsBefore: page.roundsBefore,
        defaults: page.defaults,
        cliStatus: page.cliStatus,
        cliStatusAt: page.cliStatusAt,
        statusLine: line is Map ? line.cast<String, dynamic>() : null,
        events: page.events,
        outline: previousOutline?.id == (page.agentSessionId ?? '') ? previousOutline : null,
      ),
      unconsumedPrefetchJson: json,
      fromPrefetch: true,
    );
  }

  void evictSession(ServerSpace space, String sessionId) {
    if (sessionId.isEmpty) return;
    final key = _keyOf(space, sessionId);
    _removeEntry(key);
    _inFlight.remove(key);
  }

  void evictServer(String serverId) {
    if (serverId.isEmpty) return;
    for (final key in [..._entries.keys]) {
      if (key.$2 == serverId) _removeEntry(key);
    }
    _inFlight.removeWhere((key, _) => key.$2 == serverId);
  }

  void clear() {
    _clearEpoch++;
    _entries.clear();
    _inFlight.clear();
    _totalEvents = 0;
    _activePrefetches = 0;
  }
}
