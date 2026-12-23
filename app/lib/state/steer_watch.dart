// 送進 CLI（CLI 空閒時直接送出與 ⚡ 插入当前回合）、還沒出現在紀錄裡的訊息。對應 web/src/SessionView.tsx 的 steers、
// lateSteers 與管它們的兩個 effect：送出後立即在對話最後面畫出暫時氣泡（直接送出寫「已发送」，⚡ 插入寫「插入当前回合」），
// 出現在對話裡就換成正式的一則；⚡ 插入出現時若是新的一輪的開頭（插入前這一輪就結束了），記下那則訊息，對話裡註明一句。
// 排隊中的訊息留在輸入卡上方的待發送清單（QueuePanel）與終端狀態列小膠囊，不進入對話氣泡。
// 這一輪結束（或空閒）8 秒後還沒出現的拿掉，會話不在跑了馬上拿掉。
// 對話最後面的待落地氣泡照 [SteerWatch.steers] 畫；終端狀態列小膠囊與清單的「待插入」照 [SteerWatch.inserts] 畫。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/models.dart' show QueuedMessage;
import '../logic/queue_source.dart' show userQueue;
import '../logic/steer.dart';
import '../logic/transcript.dart';

class SteerWatch extends ChangeNotifier {
  final _steers = <PendingSteer>[];
  final _late = <String>{};
  Timer? _timer;

  /// 已被先前待落地項目認領過的 `UserItem.key`：避免同一句話連送兩則時，後續紀錄更新被同一筆舊訊息誤消。
  final _claimedKeys = <String>{};

  /// 最近一次給的 CLI 與會話的狀態（還沒給過是 null，先不計時）。
  ({bool working, bool running})? _inputs;

  /// 上一次排定拿掉時的狀態，變了才重新計時。
  ({bool working, bool running, int count})? _armed;
  var _disposed = false;

  /// 所有送出後還沒出現在紀錄裡的訊息（照送出的順序：直接送出「已发送」與 ⚡ 待插入）。
  List<PendingSteer> get steers => List.unmodifiable(_steers);

  /// 僅 ⚡ 插入當前回合的訊息（供終端狀態列小膠囊與待發送清單「待插入」使用）。
  List<PendingSteer> get inserts => List.unmodifiable([
    for (final steer in _steers)
      if (steer.kind == PendingSendKind.steer) steer,
  ]);

  /// 插入前這一輪就結束了、CLI 改成新的一輪送出的訊息（紀錄裡那一項的 key）。
  Set<String> get late => Set.unmodifiable(_late);

  /// 剛以 ⚡ 送進 CLI（插入當前回合）：[items] 是送出當下的紀錄，回傳此暫存項目的 ID。
  String add(String text, List<Item> items) {
    final entry = pendingSteer(text, items, kind: PendingSendKind.steer, extraSeen: _claimedKeys);
    _steers.add(entry);
    _arm();
    notifyListeners();
    return entry.id;
  }

  /// CLI 空閒時直接送出：[items] 是送出當下的紀錄，立即在對話末尾顯示「已发送」暫時氣泡，回傳此暫存項目的 ID。
  String addSent(String text, List<Item> items) {
    final entry = pendingSteer(text, items, kind: PendingSendKind.sent, extraSeen: _claimedKeys);
    _steers.add(entry);
    _arm();
    notifyListeners();
    return entry.id;
  }

  /// 執行內核確認收到了（`input_ack` 帶回送出記錄 ID）：記在暫存項目上，紀錄裡帶著同一個 `origin.id` 的就是它。
  void bindOrigin(String id, String origin) {
    final index = _steers.indexWhere((entry) => entry.id == id);
    if (index < 0) return;
    _steers[index] = _steers[index].copyWith(originId: origin);
  }

  /// 送出失敗、未送出提示接管、或後端改為排隊時撤回對應的暫存氣泡。
  void remove(String id) {
    final before = _steers.length;
    _steers.removeWhere((entry) => entry.id == id);
    if (_steers.length == before) return;
    _arm();
    notifyListeners();
  }

  /// 在待發送清單或終端小框按「插入当前回合」（`POST /queue/{id}/send`）前先樂觀建立待插入氣泡並帶上 `fromQueueId`，
  /// 供終端狀態列小膠囊於 `sending` 期間去重；回傳快照供請求失敗時以 [rollbackPromoteToSteer] 撤回。
  ({String promotedId, String queueId, bool created}) beginPromoteToSteer(
    String queueId,
    String text,
    List<Item> items, {
    bool leader = false,
    bool Function(String body)? typed,
  }) {
    final existing = _steers.where((entry) => entry.kind == PendingSendKind.steer && entry.fromQueueId == queueId);
    if (existing.isNotEmpty) {
      return (promotedId: existing.first.id, queueId: queueId, created: false);
    }
    final display = leader ? stripLeaderPreface(text, typed: typed) : text;
    final entry = pendingSteer(
      display,
      items,
      kind: PendingSendKind.steer,
      fromQueueId: queueId,
      extraSeen: _claimedKeys,
    );
    _steers.add(entry);
    _arm();
    notifyListeners();
    return (promotedId: entry.id, queueId: queueId, created: true);
  }

  /// 「插入当前回合」請求失敗時撤回由 [beginPromoteToSteer] 樂觀建立的待插入氣泡。
  void rollbackPromoteToSteer(({String promotedId, String queueId, bool created}) snapshot) {
    if (!snapshot.created) return;
    remove(snapshot.promotedId);
  }

  /// 統籌經後端送出空閒直發訊息（[pendingId]）時，若送達瞬間 CLI 剛好轉忙而被留在 `session.queue` 等待
  /// （狀態為 `pending`/`queued`/null，且其佇列 ID 不在送出前的 [beforeIds] 內），撤回該筆樂觀建立的「已发送」氣泡，
  /// 避免同一則同時出現在待發送清單與對話的「已发送」氣泡；回傳是否已撤回。
  /// 不比對既有舊項目，也不影響同文字先前已送出的另一筆「已发送」氣泡。
  bool dropQueuedSentFor(
    String pendingId,
    List<QueuedMessage> queue, {
    required bool busy,
    required Set<String> beforeIds,
    bool Function(String body)? typed,
  }) {
    if (!busy || _steers.isEmpty) return false;
    final idx = _steers.indexWhere((entry) => entry.id == pendingId && entry.kind == PendingSendKind.sent);
    if (idx < 0) return false;
    final target = normalizeSentText(_steers[idx].text);
    final matched = userQueue(queue).any((item) {
      if (beforeIds.contains(item.id)) return false;
      final state = item.state;
      if (state == 'sending' || state == 'failed') return false;
      if (matchesNormalizedSent(target, normalizeSentText(item.text))) return true;
      final stripped = stripLeaderPreface(item.text, typed: typed);
      return stripped != item.text && matchesNormalizedSent(target, normalizeSentText(stripped));
    });
    if (!matched) return false;
    _steers.removeAt(idx);
    _arm();
    notifyListeners();
    return true;
  }

  /// 是否仍追蹤指定 ID 的 `PendingSendKind.sent` 暫時氣泡。
  bool hasSent(String id) => _steers.any((entry) => entry.id == id && entry.kind == PendingSendKind.sent);

  /// 過濾交給待發送清單（[QueuePanel]）顯示的佇列項目：
  /// 1. [excludePromoted] 為真（對話視圖）時，排除已被 ⚡ 待插入氣泡以 `fromQueueId` 接手的項目，避免送出期間清單「发送中」與對話 ⚡ 氣泡並存；
  /// 2. [idleDirect] 為真（統籌空閒直發且佇列未被失敗項目擋住）時，濾除剛送出、不在 [idleDirectBeforeIds] 中且尚未失敗的過渡佇列項，
  ///    避免同時閃現「已发送」氣泡與「排队 1 条 · 即将发送」。
  List<QueuedMessage> visibleQueue(
    List<QueuedMessage> queue, {
    required bool idleDirect,
    bool excludePromoted = false,
    Set<String> idleDirectBeforeIds = const {},
    bool Function(String body)? typed,
  }) {
    if (queue.isEmpty || _steers.isEmpty) return queue;
    final promotedIds = excludePromoted
        ? {
            for (final entry in _steers)
              if (entry.kind == PendingSendKind.steer && entry.fromQueueId != null) entry.fromQueueId!,
          }
        : const <String>{};
    final sent = [
      if (idleDirect)
        for (final entry in _steers)
          if (entry.kind == PendingSendKind.sent) normalizeSentText(entry.text),
    ];
    if (promotedIds.isEmpty && sent.isEmpty) return queue;
    return queue.where((item) {
      if (promotedIds.contains(item.id)) return false;
      if (sent.isEmpty || item.automatic || item.state == 'failed' || idleDirectBeforeIds.contains(item.id)) {
        return true;
      }
      final direct = normalizeSentText(item.text);
      var index = sent.indexWhere((wanted) => matchesNormalizedSent(wanted, direct));
      if (index < 0) {
        final stripped = stripLeaderPreface(item.text, typed: typed);
        if (stripped != item.text) {
          final normalized = normalizeSentText(stripped);
          index = sent.indexWhere((wanted) => matchesNormalizedSent(wanted, normalized));
        }
      }
      if (index < 0) return true;
      sent.removeAt(index);
      return false;
    }).toList();
  }

  /// 紀錄更新了：出現在對話裡的拿掉；僅 ⚡ 插入且不是中途插入的（新的一輪的開頭）記進 [late]。
  /// 任一項目認領到 `UserItem.key` 後，立即將該 key 寫入其餘所有未落地項目的 `seen` 與 [_claimedKeys]，
  /// 避免同文字連送兩則在後續紀錄更新時被同一筆訊息消掉第二則。
  void items(List<Item> items, {bool Function(String body)? typed}) {
    if (_steers.isEmpty) return;
    final inserted = insertedKeys(items);
    final claimed = <String>{};
    var changed = false;
    final remaining = <PendingSteer>[];

    for (final steer in _steers) {
      final item = landedItem(steer, items, claimed: claimed, typed: typed);
      if (item == null) {
        remaining.add(steer);
        continue;
      }
      claimed.add(item.key);
      _claimedKeys.add(item.key);
      if (steer.kind == PendingSendKind.steer && !inserted.contains(item.key)) _late.add(item.key);
      changed = true;
    }

    if (claimed.isNotEmpty) {
      for (var i = 0; i < remaining.length; i++) {
        remaining[i] = remaining[i].withSeen(claimed);
      }
    }
    _steers
      ..clear()
      ..addAll(remaining);

    if (!changed) return;
    _arm();
    notifyListeners();
  }

  /// 這一刻 CLI 在不在工作、會話在不在跑（會話畫面每次畫的時候給；只排計時器，不在畫的途中通知）。
  void state({required bool working, required bool running}) {
    _inputs = (working: working, running: running);
    _arm();
  }

  /// 照最近的狀態與還有幾則排拿掉的計時器（網頁端那個 effect）；跟上一次一樣就不動。
  void _arm() {
    final inputs = _inputs;
    if (inputs == null || _disposed) return;
    final key = (working: inputs.working, running: inputs.running, count: _steers.length);
    if (key == _armed) return;
    _armed = key;
    _timer?.cancel();
    _timer = null;
    if (_steers.isEmpty || (inputs.working && inputs.running)) return;
    _timer = Timer(inputs.running ? const Duration(seconds: 8) : Duration.zero, () {
      _timer = null;
      if (_disposed || _steers.isEmpty) return;
      _steers.clear();
      _arm();
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
