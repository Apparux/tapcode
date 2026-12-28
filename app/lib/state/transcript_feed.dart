// 讀 CLI 自己寫下的對話紀錄：第一次用一般請求讀最新的一段，之後紀錄檔一寫入，後端就把新增的部分從事件連線
// 推過來（follow／transcript），不輪詢。往前捲到頂端時再用一般請求讀更早的一段。
// 對應 web/src/useTranscript.ts 與 web/src/transcriptFeed.ts。
// 子代理的清單也從這條送來（對話裡的子代理卡片、像素寵物的小幫手用；子代理自己的紀錄還沒做）。
// 跳轉點的大綱（讀進來的那一段之前最後幾輪的提問）另外讀，很快。
// 還沒做的：存在這台的上次內容（冷啟動先畫出來）、會話欄滑過時預先讀好、子代理的紀錄。
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/chat_find.dart' show RemoteResults;
import '../logic/chat_images.dart' show ChatImageRef, mediaPath;
import '../logic/pet.dart' show petCrew;
import '../logic/subagents.dart';
import '../logic/transcript.dart';
import '../logic/turn_rail.dart'
    show
        HeldOutline,
        OutlinePrompt,
        outlineEnough,
        outlinePromptFromJson,
        railOutlineMax,
        railOutlineRounds,
        usableOutline;
import 'render_timing.dart';
import 'transcript_snapshot_cache.dart';
import 'workspace.dart';

/// 往前讀一次至少多出幾則提問，避免點多次「查看更早对话」才看得到先前內容。
/// 後端一頁 1.5 MB（server/src/transcript.rs 的 `WINDOW`），長的一輪光是工具輸出與頁面不顯示的
/// 紀錄（新版 Claude Code 的 `api-request-blob`）就吃掉一頁，往前讀一頁常常只讓工作過程的計數變多。改成帶
/// `prompts=`：後端一頁一頁往前接到新讀到的部分至少有這麼多則提問（一次最多讀 24 MB）。
/// 讀 3 則：點一次至少多出三輪，手機一屏放得下兩三輪的提問與收起的工作過程；再多的話每次讀得更久、留在記憶體裡的
/// 也更多，而使用者多半只想往前看幾輪。
const olderPrompts = 3;

/// 對話視圖要的：讀到的事件整理成的時間軸、還有沒有更早的內容。測試用固定的事件實作它。
abstract class TranscriptSource implements Listenable {
  /// 讀過一次了（還沒讀到時對話視圖寫「正在读取对话记录…」）。
  bool get loaded;

  /// 前面還有更早的內容；正在往前讀。
  bool get more;
  bool get older;

  /// 讀不到紀錄的原因：unbound（還沒對上 CLI 的對話）、missing、unsupported。
  String? get reason;
  EventLog get events;
  Timeline get timeline;

  /// 會話的子代理（對話裡開子代理的那一步照工具呼叫的 ID 對上，畫成卡片）。
  List<Subagent> get subagents;

  /// 紀錄裡的一張圖（你的訊息附的圖、工具讀到的圖）：縮圖帶寬高上限，看原圖時不帶。工具寫入的圖片檔讀檔案現在的
  /// 內容（縮圖與原圖一樣）。讀不到時丟錯。
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true});
  Future<void> loadOlder();
}

Future<String> locateChildFile(Api api, String session, String agent, String file, String? uuid, String? cwd) async {
  final result = await api.post<Map<String, dynamic>>('${mediaPath(session, agent)}/locate', {
    'path': file,
    if (uuid != null && uuid.isNotEmpty) 'uuid': uuid,
    'cwd': ?cwd,
  });
  return result['path'] as String;
}

Future<Uint8List> loadTranscriptImage(
  Api api,
  String session,
  ChatImageRef ref, {
  String? agent,
  required bool thumb,
}) async {
  final file = ref.file;
  if (file == null) return api.bytes(ref.path(session, agent: agent, thumb: thumb));
  final path = agent == null ? file : await locateChildFile(api, session, agent, file, ref.uuid, ref.cwd);
  final link = await api.post<Map<String, dynamic>>('${mediaPath(session, null)}/preview', {
    'path': path,
    if (agent == null && ref.uuid.isNotEmpty) 'uuid': ref.uuid,
    if (agent == null) 'cwd': ?ref.cwd,
  });
  final url = link['url'] as String;
  return api.bytes(url.startsWith('/api/v1/') ? url.substring('/api/v1'.length) : url);
}

/// 對話搜尋的「全部记录」（web/src/ChatSearch.tsx 的 RemoteSearch）：在會話綁定的那一份對話裡搜（後端的搜尋索引，只有
/// 提問與回覆），點了結果往前讀到那裡。
abstract interface class TranscriptSearch {
  /// 讀進來的那一段是哪一份對話、從紀錄檔的哪裡開始（結果照它判斷讀進來了沒有）。
  String? get conversation;
  int? get start;

  /// [folds] 是交給後端的字形對照（logic/chat_find.dart 的 foldPairs，簡繁不分）；空的不帶。
  Future<RemoteResults> searchAll(String query, {String folds = ''});

  /// 往前讀到紀錄檔的這個位置（一次後端最多讀一段，讀不到時再讀）。
  Future<void> loadOlderTo(int offset);
}

/// 跳轉點（web/src/TurnRail.tsx）：讀進來的那一段之前還有幾輪，往前讀到至少這麼多則你的訊息為止。
abstract interface class TranscriptRounds {
  int? get roundsBefore;
  Future<void> loadOlderPrompts(int prompts);
}

/// 跳轉點的大綱（web/src/useTranscript.ts 的 outline）：讀進來的那一段之前最後幾輪的提問（只有開頭的字，照先後），
/// 清單一打開就寫得出前面問了什麼。
abstract interface class TranscriptOutline {
  List<OutlinePrompt> get outline;

  /// 正在讀更多的大綱。
  bool get outlineLoading;

  /// 大綱再往前多列這麼多輪（清單要更早的時候；只讀提問的開頭，很快）。列到上限時是 null，照舊往前讀對話。
  void Function(int rounds)? get moreOutline;
}

class TranscriptFeed extends ChangeNotifier
    implements TranscriptSource, TranscriptSearch, TranscriptRounds, TranscriptOutline {
  TranscriptFeed(this.space, this.session) {
    final cached = TranscriptSnapshotCache.shared.get(space, session);
    if (cached != null) {
      _hydrate(cached);
    }
    TranscriptSnapshotCache.shared.noteFeedOpened(space, session);
    space.listen(_message);
    space.onReady(_refollow);
    _fetchLatest();
  }

  final ServerSpace space;
  final String session;

  /// 已對上 CLI 的紀錄檔（檔案可能還沒寫出第一行）。
  var available = false;

  @override
  var loaded = false;

  @override
  var more = false;
  @override
  int? roundsBefore;

  @override
  String? reason;
  CliStatus? defaults;
  String? cliStatus;
  int? cliStatusAt;

  /// 會話的子代理（事件連線送來的清單）：對話裡開子代理的那一步畫成卡片。
  @override
  List<Subagent> subagents = const [];

  /// 在跑的子代理（最多三個，照開始的先後）：輸入卡上的像素寵物一個一隻小號的幫忙推工作膠囊。
  List<String> crew = const [];

  /// Claude Code 交給 statusLine 的資料（模型、上下文、額度…），比紀錄更即時。
  Map<String, dynamic>? statusLine;

  @override
  var older = false;

  ({EventLog events, int start, int cursor})? _state;
  String? _id;
  int? _parser;
  TimelineCache? _cache;
  var _closed = false;
  var _following = false;
  var _loadedOlder = false;
  var _receivedLivePush = false;

  void _hydrate(TranscriptSnapshot snapshot) {
    _id = snapshot.agentSessionId;
    _parser = snapshot.parser;
    _state = (
      events: EventLog(
        list: List<TranscriptEvent>.of(snapshot.events),
        length: snapshot.events.length,
        contentCursor: snapshot.contentCursor,
      ),
      start: snapshot.start,
      cursor: snapshot.cursor,
    );
    available = true;
    loaded = true;
    more = snapshot.more;
    roundsBefore = snapshot.roundsBefore;
    reason = null;
    defaults = snapshot.defaults;
    cliStatus = snapshot.cliStatus;
    cliStatusAt = snapshot.cliStatusAt;
    statusLine = snapshot.statusLine;
    _outline = snapshot.outline;
  }

  void _saveSnapshot() {
    final current = _state;
    final id = _id;
    if (_closed || !available || current == null || id == null) return;
    TranscriptSnapshotCache.shared.put(
      space,
      session,
      TranscriptSnapshot(
        agentSessionId: id,
        parser: _parser,
        start: current.start,
        cursor: current.cursor,
        more: more,
        roundsBefore: roundsBefore,
        defaults: defaults,
        cliStatus: cliStatus,
        cliStatusAt: cliStatusAt,
        statusLine: statusLine,
        events: logEvents(current.events),
        contentCursor: current.events.contentCursor,
        outline: _outline,
      ),
    );
  }

  // ── 跳轉點的大綱：手上的、要列幾輪、正在讀的那一次（條件沒變就不重讀）、上一次讀不到的那一次（不一直重試）。 ──
  HeldOutline? _outline;
  var _outlineLimit = railOutlineRounds;
  ({String id, int before, int limit, int token})? _outlineAsking;
  ({String id, int before, int limit})? _outlineFailed;
  var _outlineToken = 0;

  @override
  var outlineLoading = false;

  @override
  List<OutlinePrompt> get outline => more ? (usableOutline(_outline, _id, start) ?? const []) : const [];

  @override
  void Function(int rounds)? get moreOutline => _outlineLimit < railOutlineMax ? _growOutline : null;

  void _growOutline(int rounds) {
    _outlineLimit = math.min(railOutlineMax, _outlineLimit + math.max(1, rounds));
    // 當下就寫正在讀：清單看到還在讀，才不會趁讀之前的空檔再要一批。
    outlineLoading = true;
    notifyListeners();
    _syncOutline();
  }

  /// 前面還有沒讀進來的輪次時讀大綱。對話自己往前讀（起點往前移）時手上的與正在讀的照樣能用，不重讀；換了對話、
  /// 要更多輪、起點跑到它列到的位置後面（整份重讀了）才再讀。讀不到不影響對話。
  void _syncOutline() {
    if (_closed) return;
    final id = _id;
    final before = start;
    final ready = available && more && id != null && before != null && before > 0;
    if (!ready || outlineEnough(_outline, id, before, _outlineLimit)) {
      _outlineAsking = null;
      if (outlineLoading) {
        outlineLoading = false;
        notifyListeners();
      }
      return;
    }
    final asking = _outlineAsking;
    if (asking != null && asking.id == id && asking.limit == _outlineLimit && asking.before >= before) return;
    final failed = _outlineFailed;
    if (failed != null && failed.id == id && failed.limit == _outlineLimit && failed.before == before) {
      if (outlineLoading) {
        outlineLoading = false;
        notifyListeners();
      }
      return;
    }
    final token = ++_outlineToken;
    final limit = _outlineLimit;
    _outlineAsking = (id: id, before: before, limit: limit, token: token);
    if (!outlineLoading) {
      outlineLoading = true;
      notifyListeners();
    }
    space.api
        .get<Map<String, dynamic>>('$_path/prompts?before=$before&limit=$limit')
        .then((json) {
          if (_closed || _outlineAsking?.token != token) return;
          final list = json['prompts'];
          _outline = (
            id: json['agentSessionId'] as String? ?? '',
            before: before,
            limit: limit,
            prompts: [
              if (list is List)
                for (final item in list)
                  if (item is Map && item['offset'] is num) outlinePromptFromJson(item.cast<String, dynamic>()),
            ],
          );
          _saveSnapshot();
        })
        .catchError((Object _) {
          if (!_closed && _outlineAsking?.token == token) _outlineFailed = (id: id, before: before, limit: limit);
        })
        .whenComplete(() {
          if (_closed || _outlineAsking?.token != token) return;
          _outlineAsking = null;
          outlineLoading = false;
          notifyListeners();
          _syncOutline();
        });
  }

  @override
  EventLog get events => _state?.events ?? emptyLog;
  @override
  int? get start => _state?.start;
  @override
  String? get conversation => _id;

  @override
  Future<RemoteResults> searchAll(String query, {String folds = ''}) async => RemoteResults.fromJson(
    await space.api.get<Map<String, dynamic>>(
      '/sessions/${Uri.encodeComponent(session)}/search?q=${Uri.encodeQueryComponent(query)}'
      '${folds.isEmpty ? '' : '&folds=${Uri.encodeQueryComponent(folds)}'}',
    ),
  );

  @override
  Future<void> loadOlderTo(int offset) => _loadOlder(to: offset);

  @override
  Future<void> loadOlderPrompts(int prompts) => _loadOlder(prompts: prompts);

  /// 整理成對話視圖的時間軸（新內容接在後面時只重建最後一輪）。
  @override
  Timeline get timeline {
    final cache = buildTimelineIncremental(events, _cache);
    _cache = cache;
    return cache.timeline;
  }

  String get _path => '/sessions/${Uri.encodeComponent(session)}/transcript';

  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) =>
      loadTranscriptImage(space.api, session, ref, thumb: thumb);

  Future<void> _fetchLatest() async {
    try {
      final json = await TranscriptSnapshotCache.shared.consumeOrFetch(
        space,
        session,
        () => space.api.get<Map<String, dynamic>>(_path),
      );
      _apply(json, fromLatestFetch: true);
    } on ApiError {
      // 讀不到（斷線、後端重啟）：事件連線連上後從頭推。
    } finally {
      _follow();
    }
  }

  /// 向事件連線登記要看這份紀錄，從手上的游標接著送（什麼都沒有時後端送最新的一段）。
  void _follow() {
    if (_closed) return;
    _following = true;
    space.send({'type': 'follow', 'id': session, 'cursor': _state?.cursor});
  }

  /// 事件連線重新連上：重新登記，從手上的游標接著送。
  void _refollow() {
    if (_following) _follow();
  }

  void _message(Map<String, dynamic> message) {
    if (_closed || message['id'] != session) return;
    // 子代理的清單：看著這個會話的對話時，清單一變後端就送來（events.rs 的 follow）。
    if (message['type'] == 'subagents') {
      final list = message['subagents'];
      subagents = [
        if (list is List)
          for (final item in list)
            if (item is Map && item['id'] is String) Subagent.fromJson(item.cast<String, dynamic>()),
      ];
      final next = petCrew([
        for (final agent in subagents)
          (
            id: agent.id,
            running: agent.state == SubagentState.running,
            startedAt: agent.startedAt,
            updatedAt: agent.updatedAt,
          ),
      ]);
      if (!listEquals(next, crew)) crew = next;
      // 清單一變（開始、用了工具、結束）就重畫：對話裡的子代理卡片寫著狀態與用了幾次工具。
      notifyListeners();
      return;
    }
    if (message['type'] != 'transcript' || message['agent'] != null) return;
    final page = message['page'];
    // 效能指標：收到新的對話內容（處理完、畫完由會話畫面接著量，見 state/render_timing.dart）。
    if (page is Map && page['events'] is List && (page['events'] as List).isNotEmpty) {
      RenderTiming.instance.noteReceived(session);
    }
    if (page is Map) _apply(page.cast<String, dynamic>());
  }

  void _apply(Map<String, dynamic> json, {bool fromLatestFetch = false}) {
    if (_closed) return;
    final page = TranscriptPage.fromJson(json);
    // 還沒寫出第一行的新對話也算對上了，對話視圖先顯示空白狀態。
    final bound = page.available || (page.reason == 'missing' && (page.agentSessionId ?? '').isNotEmpty);
    final id = page.agentSessionId ?? '';
    if (!bound) {
      _state = null;
      _cache = null;
      available = false;
      loaded = true;
      more = false;
      roundsBefore = null;
      reason = page.reason;
      defaults = page.defaults;
      TranscriptSnapshotCache.shared.evictSession(space, session);
      notifyListeners();
      return;
    }
    final at = _state;
    if (at != null && page.reset != true) {
      if (fromLatestFetch) {
        if (_id == id && _parser == page.parser && page.start == at.start && page.cursor == at.cursor) {
          // 與快取首幀水合的頁面完全一致：保留既有時間軸快取避免重複排版，僅同步最新狀態欄位與大綱。
          final nextLine = json['statusLine'] is Map ? (json['statusLine'] as Map).cast<String, dynamic>() : statusLine;
          final nextDefaults = page.defaults ?? defaults;
          final changed =
              more != page.more ||
              roundsBefore != page.roundsBefore ||
              reason != null ||
              cliStatus != page.cliStatus ||
              cliStatusAt != page.cliStatusAt ||
              !identical(defaults, nextDefaults) ||
              !identical(statusLine, nextLine);
          more = page.more;
          roundsBefore = page.roundsBefore;
          reason = null;
          defaults = nextDefaults;
          cliStatus = page.cliStatus;
          cliStatusAt = page.cliStatusAt;
          statusLine = nextLine;
          _saveSnapshot();
          if (changed) notifyListeners();
          _syncOutline();
          return;
        }
        final continuesFromLatest = _id == id && _parser == page.parser && page.start == at.cursor;
        if (!continuesFromLatest && (_receivedLivePush || _loadedOlder) && _id == id && _parser == page.parser) {
          if (page.cursor > at.cursor) _follow();
          return;
        }
      } else {
        if (_id != id || _parser != page.parser) {
          // 換了對話，或後端更新後解析方式變了：丟掉手上的事件，請後端從最新的一段重送。
          _state = null;
          _cache = null;
          _follow();
          return;
        }
        if (page.start != at.cursor) {
          // 接不上手上的內容（重連前後的舊頁）：比手上新就請後端從手上的游標接著送，否則不理。
          if (page.cursor > at.cursor) _follow();
          return;
        }
      }
    }
    final continues =
        at != null && page.reset != true && _id == id && _parser == page.parser && page.start == at.cursor;
    _id = id;
    _parser = page.parser;
    _state = mergePage(continues ? at : null, page, continues ? PageDirection.newer : PageDirection.initial);
    if (!continues) _cache = null;
    if (!fromLatestFetch) _receivedLivePush = true;
    available = true;
    loaded = true;
    if (!continues) {
      more = page.more;
      roundsBefore = page.roundsBefore;
    }
    if (page.defaults != null) defaults = page.defaults;
    reason = null;
    cliStatus = page.cliStatus;
    cliStatusAt = page.cliStatusAt;
    final line = json['statusLine'];
    if (line is Map) statusLine = line.cast<String, dynamic>();
    _saveSnapshot();
    notifyListeners();
    if (!continues) _syncOutline();
  }

  /// 往前讀（「读取更早的内容」、捲到頂端、畫面沒填滿時）：照輪讀到至少 [olderPrompts] 則提問，不照位元組只讀一段。
  /// 同時只讀一次：同一段讀兩次併進來就重複了。
  @override
  Future<void> loadOlder() => _loadOlder(prompts: olderPrompts);

  /// 往前讀一段；給了 [to] 就讀到紀錄檔的那個位置（對話搜尋「全部记录」的結果），給了 [prompts] 就讀到至少這麼多則
  /// 你的訊息為止（跳轉點一次多一批輪次）。
  Future<void> _loadOlder({int? to, int? prompts}) async {
    final current = _state;
    if (current == null || older || current.start <= 0) return;
    older = true;
    notifyListeners();
    try {
      final reach = to != null
          ? '&to=${to < 0 ? 0 : to}'
          : prompts != null && prompts > 0
          ? '&prompts=$prompts'
          : '';
      final json = await space.api.get<Map<String, dynamic>>('$_path?before=${current.start}$reach');
      if (_closed) return;
      final page = TranscriptPage.fromJson(json);
      if (!page.available || page.agentSessionId != _id) {
        // 這中間換了對話：整份重讀。
        _state = null;
        _cache = null;
        _follow();
        return;
      }
      // 讀的這段時間又接上了新內容：照現在手上的接在前面。
      final now = _state;
      if (now == null || now.start != current.start) return;
      _state = mergePage(now, page, PageDirection.older);
      _loadedOlder = true;
      _cache = null;
      more = page.more;
      roundsBefore = page.roundsBefore;
    } on ApiError {
      // 讀不到：留著「更早的内容」讓使用者再點一次。
    } finally {
      older = false;
      if (!_closed) {
        notifyListeners();
        _syncOutline();
      }
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    TranscriptSnapshotCache.shared.noteFeedClosed(space, session);
    space.unlisten(_message);
    space.offReady(_refollow);
    if (_following) space.send({'type': 'unfollow', 'id': session});
  }

  @override
  void dispose() {
    if (!_closed) close();
    super.dispose();
  }
}
