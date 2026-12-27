// 會話最後一輪摘要的共用快取與按需尾段讀取服務（供標籤頁總覽卡片與側欄快速翻看共用）：
// - 已掛載 TranscriptFeed 的會話直接由記憶體時間軸寫入最後一則提問（ask）與最後回覆開頭（reply），零網路請求。
// - 未掛載且尚無快取的會話，在總覽打開期間僅針對目前可視範圍內的卡片，以單條佇列逐一呼叫
//   `GET /sessions/{id}/transcript`（不帶參數＝尾段），提取幾行摘要後立即丟棄原始事件，不保留整份紀錄。
// - 快取鍵為「會話 ID ＋ activity.lastOutputAt」，沒有新輸出就不重讀；總覽關閉時立即清空尚未開始的讀取。
import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../api/models.dart';
import '../logic/agent_kinds.dart' show terminalLike;
import '../logic/tab_overview.dart' show TranscriptDigest, extractTranscriptDigest;
import '../logic/transcript.dart' show AssistantItem, Item, PlanItem, TranscriptPage, UserItem, buildTimeline;
import 'workspace.dart' show ServerSpace;

/// 單個會話的最後一輪純文字摘要：[ask] 為使用者最後說的那句，[reply] 為最後回覆的開頭。
typedef SessionDigest = ({String? ask, String? reply});

class _CachedDigest {
  const _CachedDigest({required this.digest, required this.lastOutputAt});

  final SessionDigest? digest;
  final int? lastOutputAt;
}

/// 供測試替換尾段讀取請求的函式簽名。
typedef SessionTranscriptFetcher = Future<Map<String, dynamic>> Function(ServerSpace space, String sessionId);

class SessionDigests extends ChangeNotifier {
  SessionDigests({SessionTranscriptFetcher? fetcher}) : _fetcher = fetcher ?? _defaultFetch;

  static final SessionDigests instance = SessionDigests();

  static Future<Map<String, dynamic>> _defaultFetch(ServerSpace space, String sessionId) =>
      space.api.get<Map<String, dynamic>>('/sessions/${Uri.encodeComponent(sessionId)}/transcript');

  SessionTranscriptFetcher _fetcher;

  final _cache = <String, _CachedDigest>{};
  final _liveSignatures = <String, String>{};
  final _liveMounted = <String>{};
  final _queue = Queue<({Session session, ServerSpace space})>();
  String? _inFlightId;
  int _generation = 0;

  @visibleForTesting
  int get pendingCount => _queue.length;

  @visibleForTesting
  bool get isFetching => _inFlightId != null;

  @visibleForTesting
  set debugFetcher(SessionTranscriptFetcher? custom) {
    _fetcher = custom ?? _defaultFetch;
  }

  /// 讀取目前已快取的摘要；尚未讀到或無對話內容時傳回 null（呼叫端先以 topic／cli.step 顯示）。
  SessionDigest? digestOf(Session session) => _cache[session.id]?.digest;

  /// 按會話 ID 直接查快取摘要。
  SessionDigest? digestById(String sessionId) => _cache[sessionId]?.digest;

  /// 該會話的快取是否仍對應最新的 `activity.lastOutputAt`（或正由已掛載的對話畫面即時同步）。
  bool isFresh(Session session) {
    if (_liveMounted.contains(session.id)) return true;
    final entry = _cache[session.id];
    if (entry == null) return false;
    return entry.lastOutputAt == session.lastOutputAt;
  }

  /// 由已掛載的對話畫面直接同步記憶體中的時間軸摘要。
  /// 串流長回覆超過開頭 2000 碼元後，開頭簽名不變即直接略過，避免每個 token 重跑字串整理。
  void observeItems(String sessionId, List<Item> items, {int? lastOutputAt, bool live = true}) {
    if (live) _liveMounted.add(sessionId);
    final sig = _headSignature(items);
    if (_liveSignatures[sessionId] == sig && _cache.containsKey(sessionId)) {
      final prev = _cache[sessionId]!;
      if (prev.lastOutputAt != lastOutputAt) {
        _cache[sessionId] = _CachedDigest(digest: prev.digest, lastOutputAt: lastOutputAt);
      }
      return;
    }
    _liveSignatures[sessionId] = sig;
    final extracted = extractTranscriptDigest(items);
    _store(sessionId, extracted, lastOutputAt: lastOutputAt);
  }

  static String _headSignature(List<Item> items) {
    String userHead = '';
    var userIdx = -1;
    for (var i = items.length - 1; i >= 0; i--) {
      final item = items[i];
      if (item is UserItem) {
        final origin = item.origin;
        if (origin != null && origin.source != 'user') continue;
        final raw = origin?.preface?.body ?? item.text;
        if (raw.isNotEmpty) {
          userHead = raw.length <= 600 ? raw : raw.substring(0, 600);
          userIdx = i;
          break;
        }
      }
    }
    String replyPhase = '';
    String replyHead = '';
    final start = userIdx >= 0 ? userIdx + 1 : 0;
    for (var i = items.length - 1; i >= start; i--) {
      final item = items[i];
      if (item is AssistantItem && item.text.isNotEmpty) {
        replyPhase = item.phase ?? '';
        replyHead = item.text.length <= 2000 ? item.text : item.text.substring(0, 2000);
        if (item.phase != 'commentary') break;
      } else if (item is PlanItem && replyHead.isEmpty && item.text.isNotEmpty) {
        replyPhase = 'plan';
        replyHead = item.text.length <= 2000 ? item.text : item.text.substring(0, 2000);
      }
    }
    return '$userIdx|$userHead|$replyPhase|$replyHead';
  }

  /// 對話畫面卸載時解除即時標記，但保留已算好的兩句純文字摘要供總覽與側欄繼續使用。
  void unmountLive(String sessionId, {int? lastOutputAt}) {
    _liveMounted.remove(sessionId);
    final existing = _cache[sessionId];
    if (existing != null && lastOutputAt != null && existing.lastOutputAt != lastOutputAt) {
      _cache[sessionId] = _CachedDigest(digest: existing.digest, lastOutputAt: lastOutputAt);
    }
  }

  /// 將目前可視範圍內的卡片排入單線佇列（一次只讀一個）；不在可視範圍內的舊排隊項會被替換掉。
  void prefetchVisible(Iterable<({Session session, ServerSpace space})> visible) {
    _queue.clear();
    final seen = <String>{};
    for (final item in visible) {
      final id = item.session.id;
      if (!seen.add(id)) continue;
      if (id == _inFlightId) continue;
      if (terminalLike(item.session.agent)) continue;
      if (isFresh(item.session)) continue;
      _queue.addLast(item);
    }
    _pump();
  }

  /// 供側欄快速翻看單一會話時插隊讀取尾段摘要（若已有最新快取則不發請求）。
  void request(Session session, ServerSpace space) {
    if (terminalLike(session.agent) || isFresh(session) || session.id == _inFlightId) return;
    final existing = _queue.where((item) => item.session.id != session.id).toList();
    _queue
      ..clear()
      ..addFirst((session: session, space: space))
      ..addAll(existing);
    _pump();
  }

  /// 總覽關閉或翻看結束時立即清空尚未開始的排隊請求。
  void cancelPending() {
    _queue.clear();
    _generation++;
  }

  /// 會話被刪除時清掉對應快取。
  void remove(String sessionId) {
    _liveMounted.remove(sessionId);
    _liveSignatures.remove(sessionId);
    _queue.removeWhere((item) => item.session.id == sessionId);
    if (_cache.remove(sessionId) != null) {
      notifyListeners();
    }
  }

  void _store(String sessionId, TranscriptDigest extracted, {required int? lastOutputAt}) {
    final SessionDigest? next = extracted.isEmpty ? null : (ask: extracted.lastUser, reply: extracted.lastReply);
    final prev = _cache[sessionId];
    final changed = prev?.digest?.ask != next?.ask || prev?.digest?.reply != next?.reply;
    _cache[sessionId] = _CachedDigest(digest: next, lastOutputAt: lastOutputAt);
    if (changed) notifyListeners();
  }

  void _pump() {
    if (_inFlightId != null || _queue.isEmpty) return;
    final next = _queue.removeFirst();
    final session = next.session;
    if (isFresh(session)) {
      scheduleMicrotask(_pump);
      return;
    }
    final gen = _generation;
    final expectedOutputAt = session.lastOutputAt;
    _inFlightId = session.id;
    unawaited(_fetchOne(next.space, session, expectedOutputAt, gen));
  }

  Future<void> _fetchOne(ServerSpace space, Session session, int? expectedOutputAt, int gen) async {
    try {
      final json = await _fetcher(space, session.id);
      // 若讀取期間該會話已被掛載並由即時 TranscriptFeed 接手，以即時內容為準。
      if (!_liveMounted.contains(session.id)) {
        final page = TranscriptPage.fromJson(json);
        if (page.available && page.events.isNotEmpty) {
          final timeline = buildTimeline(page.events);
          final extracted = extractTranscriptDigest(timeline.items);
          _store(session.id, extracted, lastOutputAt: expectedOutputAt);
        } else {
          // 記下當前 lastOutputAt，避免對尚無紀錄或綁定前的會話反覆重試，直到有新輸出為止。
          _store(session.id, const TranscriptDigest(), lastOutputAt: expectedOutputAt);
        }
      }
    } catch (_) {
      // 網路暫時失敗時同樣記下此輪時間戳，等下次有新動靜或重新載入時再讀，避免無窮重試。
      if (!_liveMounted.contains(session.id) && !_cache.containsKey(session.id)) {
        _cache[session.id] = _CachedDigest(digest: null, lastOutputAt: expectedOutputAt);
      }
    } finally {
      _inFlightId = null;
      if (gen == _generation && _queue.isNotEmpty) {
        _pump();
      }
    }
  }

  void clearAll() {
    _generation++;
    _queue.clear();
    _inFlightId = null;
    _liveMounted.clear();
    _liveSignatures.clear();
    _cache.clear();
    _fetcher = _defaultFetch;
    notifyListeners();
  }

  @visibleForTesting
  void reset() => clearAll();
}
