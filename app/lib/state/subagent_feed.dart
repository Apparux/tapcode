// 子代理的過程（web/src/subagents.ts 的 useSubagentTranscript，與 transcriptFeed.ts 的 followTranscript 給了 agent 的
// 那一種）：打開時用一般請求讀最新的一段（GET /sessions/{id}/subagents/{agent}/transcript），之後它的紀錄一寫入，後端
// 就把新增的部分從事件連線推過來（follow 帶 agent，推來的是 `subagent-transcript`），不輪詢。不往前讀（網頁端
// 給對話視圖的 more、older 都是 false）。清單屬於主會話；圖片識別碼只對子代理自己的紀錄有效。
import 'package:flutter/foundation.dart';

import '../logic/chat_images.dart' show ChatImageRef;
import '../logic/subagents.dart';
import '../logic/transcript.dart';
import 'transcript_feed.dart';
import 'workspace.dart';

/// 子代理的過程給對話視圖的資料，加上讀不到的時候（網頁端寫「读不到这个子代理的记录」）。測試用固定的事件實作它。
abstract interface class SubagentSource implements TranscriptSource {
  /// 第一次讀就失敗、之後也還沒推來任何一段。
  bool get failed;
}

class SubagentFeed extends ChangeNotifier implements SubagentSource {
  SubagentFeed(this.space, this.session, this.agent, {required this.parent}) {
    space.listen(_message);
    space.onReady(_refollow);
    _fetch();
  }

  final ServerSpace space;
  final String session;

  /// 子代理的 ID（`agent-<id>.jsonl` 的 `<id>`）。
  final String agent;

  /// 主會話提供子代理清單。
  final TranscriptSource parent;

  ({EventLog events, int start, int cursor})? _state;
  TimelineCache? _cache;
  var _failed = false;
  var _closed = false;
  var _following = false;

  @override
  bool get failed => _failed && _state == null;

  @override
  bool get loaded => _state != null;

  @override
  bool get more => false;

  @override
  bool get older => false;

  @override
  String? get reason => null;

  @override
  EventLog get events => _state?.events ?? emptyLog;

  /// 整理成對話視圖的時間軸（新內容接在後面時只重建最後一輪）。
  @override
  Timeline get timeline {
    final cache = buildTimelineIncremental(events, _cache);
    _cache = cache;
    return cache.timeline;
  }

  @override
  List<Subagent> get subagents => parent.subagents;

  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) =>
      loadTranscriptImage(space.api, session, ref, agent: agent, thumb: thumb);

  @override
  Future<void> loadOlder() async {}

  String get _path => '/sessions/${Uri.encodeComponent(session)}/subagents/${Uri.encodeComponent(agent)}/transcript';

  Future<void> _fetch() async {
    try {
      final json = await space.api.get<Map<String, dynamic>>(_path);
      _apply(json);
    } catch (_) {
      // 讀不到（找不到這個子代理、斷線、回應不對）：照樣向事件連線登記，之後推來了就換成內容。
      if (!_closed && _state == null) {
        _failed = true;
        notifyListeners();
      }
    } finally {
      _follow();
    }
  }

  /// 向事件連線登記要看這個子代理的過程，從手上的游標接著送（什麼都沒有時後端送最新的一段）。
  void _follow() {
    if (_closed) return;
    _following = true;
    space.send({'type': 'follow', 'id': session, 'agent': agent, 'cursor': _state?.cursor});
  }

  /// 事件連線重新連上：重新登記，從手上的游標接著送。
  void _refollow() {
    if (_following) _follow();
  }

  void _message(Map<String, dynamic> message) {
    if (_closed || message['type'] != 'subagent-transcript') return;
    if (message['id'] != session || message['agent'] != agent) return;
    final page = message['page'];
    if (page is Map) _apply(page.cast<String, dynamic>());
  }

  void _apply(Map<String, dynamic> json) {
    if (_closed) return;
    final page = TranscriptPage.fromJson(json);
    final at = _state;
    final continues = at != null && page.reset != true && page.start == at.cursor;
    if (at != null && page.reset != true && !continues) {
      // 接不上手上的內容（重連前後的舊頁）：比手上新就請後端從手上的游標接著送，否則不理。
      if (page.cursor > at.cursor) _follow();
      return;
    }
    _state = mergePage(continues ? at : null, page, continues ? PageDirection.newer : PageDirection.initial);
    if (!continues) _cache = null;
    _failed = false;
    notifyListeners();
  }

  void close() {
    _closed = true;
    space.unlisten(_message);
    space.offReady(_refollow);
    if (_following) space.send({'type': 'unfollow', 'id': session, 'agent': agent});
  }

  @override
  void dispose() {
    if (!_closed) close();
    super.dispose();
  }
}
