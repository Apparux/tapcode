// 回放等 PTY 的大小到了才交出去（api/stream.dart 的 SessionStream、ReplayFetch）：後端接上時先送 attached、回放、最後才送
// PTY 的大小（server/src/stream.rs 的 handle）。終端照解析當下的欄數排，回放要照 PTY 的寬度解析才對。接上之後收到的輸出
// 先攢著，大小到了先照它改終端，再照收到的順序交出去；萬一沒有 size，收到 control 或 status 時也交。
// 後端記下改大小以後（server/src/replay.rs 的 Resize），回放裡夾著 resize：先是第一框那時的大小，之後每一次改大小都在
// 它記著的那一框後面。輸出是照當時的大小畫的（bash 這類改大小時重畫提示符的程式，照現在的大小解析會多清掉或多留下一兩行），
// 攢著的連同改大小照收到的順序交出去，最後才照 PTY 現在的大小（見 [ReplayHold.sized]）。舊版的後端不送 resize，照以前的
// 做法。逐行照 web/src/replayHold.ts；測試在 test/logic/replay_hold_test.dart。

/// 攢著的一項：一框輸出（[item]），或回放裡記著的一次改大小（序號 [after] 那一框之後是 [cols]×[rows]）。
class _Held<T> {
  _Held.frame(this.sequence, T this.item) : after = null, cols = 0, rows = 0;
  _Held.size(int this.after, this.cols, this.rows) : sequence = 0, item = null;

  final int sequence;
  final T? item;
  final int? after;
  final int cols;
  final int rows;

  bool get sized => after != null;
}

class ReplayHold<T> {
  List<_Held<T>>? _items;

  /// 正在攢（接上了、大小還沒到）。
  bool get holding => _items != null;

  /// 攢著的裡面有回放記著的改大小（後端記下改大小以後才送）：大小到了先照順序交出去（輸出照當時的大小解析），最後才照
  /// PTY 現在的大小；沒有的照以前，先照現在的大小再交。
  bool get sized => _items?.any((held) => held.sized) ?? false;

  /// 接上了：之後收到的輸出先攢著。
  void start() => _items = [];

  /// 收到一框：在攢就記下、傳回 true；不在攢時傳回 false（呼叫的一方直接交出去）。
  bool hold(int sequence, T item) {
    final items = _items;
    if (items == null) return false;
    items.add(_Held.frame(sequence, item));
    return true;
  }

  /// 收到回放裡記著的一次改大小（序號 [after] 那一框之後是這個大小）：在攢就排在攢著的輸出後面、傳回 true；不在攢時傳回
  /// false（呼叫的一方照順序改）。
  bool resize(int after, int cols, int rows) {
    final items = _items;
    if (items == null) return false;
    items.add(_Held.size(after, cols, rows));
    return true;
  }

  /// 照收到的順序交出去（大小到了，或萬一沒送大小），之後不再攢：輸出交給 [deliver]，改大小交給 [resize]（沒給就略過，
  /// 照以前的做法）。
  void release(void Function(T item) deliver, [void Function(int cols, int rows)? resize]) {
    final items = _items;
    _items = null;
    for (final held in items ?? <_Held<T>>[]) {
      if (held.sized) {
        resize?.call(held.cols, held.rows);
      } else {
        deliver(held.item as T);
      }
    }
  }

  /// 補齊的那一份已經有的（序號不超過 [sequence] 的輸出、在它前面的改大小）不再交出去；記在它那一框之後的改大小留著
  /// （補齊的那一份不一定收到了，再改一次也一樣）。
  void drop(int sequence) =>
      _items?.removeWhere((held) => held.sized ? held.after! < sequence : held.sequence <= sequence);

  /// 不要了（斷了、從頭重新接上、畫面收掉）：傳回攢著的第一框的序號（斷在大小之前時，游標退回它前面、重連時再要一次，
  /// 不照錯的寬度解析）；沒有攢著的是 null。
  int? clear() {
    final items = _items;
    _items = null;
    for (final held in items ?? <_Held<T>>[]) {
      if (!held.sized) return held.sequence;
    }
    return null;
  }
}
