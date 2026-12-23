// 在背景補齊終端：手機只看對話時，會話串流從頭接上只拿最近一段輸出（api/stream.dart 的 replayTail，不必下載、解析整份
// 回放）；以前切到終端時才從頭重新接上拿完整的（網頁端也是），終端先清成空白，等下載、解析完才畫出來（後端每個會話最多
// 留 8 MB，正式環境多數會話在 7–8 MB），要等一兩秒。這裡改成停在這個會話一下（[TerminalPreload.delay]）就在背景補齊：
// - 另開一條只收不送的連線拿完整的回放（[SessionStream.fetchFull]），這一條照舊：輸入、輸入權、連線狀態不受影響，送出也
//   不會因為重新接上而失敗。
// - 寫進影子終端（[SessionTerminal.beginShadow]），分小段解析、段與段之間讓出時間給畫面；看得到的畫面與讀 CLI 選單的
//   照舊用原本那一份。影子終端照那一條收到的 PTY 大小解析（[SessionTerminal.resizeShadow]）。
// - 回放到齊、也追上這一條連線收到的輸出、影子終端解析完時一次換上，這一條從補齊的序號接著寫（[SessionStream.adoptFull]）。
// - 只補看著的那個會話；快速滑過的、不看了的不補（沒人在等的話取消）。補不成時照舊畫著最近那一段，隔一陣子再補（連著補不成
//   隔得越久，[retryDelay]）；有人在等（切到終端、複製輸出）時照以前的做法從頭重新接上（[TerminalPreload.fallback]）。
// - 補齊的那一份前面的輸出沒有保留（後端送 gap）：換上時告訴畫面（[TerminalPreload.onCommitted]），看終端時提示一次。
// 切到終端、複製輸出時還沒補完：先照舊畫著最近那一段，補齊了一次換上（以前先清成空白）。跟網頁端 web/src/terminalPreload.ts
// 同一套。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../api/stream.dart' show FullReplay;
import 'session_terminal.dart';

/// 開一條拿完整回放的連線（[SessionStream.fetchFull]）。
typedef FetchFull = FullReplay Function({
  required void Function(int cols, int rows) onSize,
  required void Function(int sequence, Uint8List data) onFrame,
  required void Function() onGap,
  required void Function() onReplayed,
  required void Function() onFailed,
});

/// 開一條可指定尾端視窗並接收模式還原與更早歷史標記的回放連線（L1 互動視窗／L2 完整歷史）。
typedef FetchWindow = FullReplay Function({
  required void Function(int cols, int rows) onSize,
  required void Function(int sequence, Uint8List data) onFrame,
  required void Function() onGap,
  required void Function() onReplayed,
  required void Function() onFailed,
  int? tailBytes,
  int? tailLines,
  void Function(String modes)? onModes,
  void Function(bool hasOlder)? onMeta,
});

/// 看著這個會話停這麼久才在背景補齊：快速滑過的會話不下載整份回放（網頁端的 PRELOAD_DELAY）。
const preloadDelay = Duration(milliseconds: 1500);

/// 補不成之後隔多久再補：連著失敗的次數越多隔越久，從 3 秒起每次加倍，最多一分鐘（例如後端的連線數到了上限；網頁端
/// terminalPreload.ts 的 retryDelay）。次方先封頂：加倍六次已經超過一分鐘，次數再多也不會溢位。
Duration retryDelay(int failures) =>
    Duration(milliseconds: math.min(60000, preloadDelay.inMilliseconds << failures.clamp(0, 6)));

class TerminalPreload {
  TerminalPreload({
    required this.terminal,
    FetchFull? fetch,
    this.fetchWindow,
    required this.cursor,
    required this.adopt,
    this.adoptWindow,
    this.fallback,
    this.onCommitted,
    this.delay = preloadDelay,
    this.windowLimits,
    this.windowMaxLines,
  }) : assert(fetch != null || fetchWindow != null, 'fetch 或 fetchWindow 至少須提供其一'),
       fetch = fetch ??
           (({required onSize, required onFrame, required onGap, required onReplayed, required onFailed}) =>
               fetchWindow!(
                 onSize: onSize,
                 onFrame: onFrame,
                 onGap: onGap,
                 onReplayed: onReplayed,
                 onFailed: onFailed,
               ));

  final SessionTerminal terminal;
  final FetchFull fetch;
  final FetchWindow? fetchWindow;

  /// 這一條連線收到的最新輸出序號（[SessionStream.cursor]）。
  final int Function() cursor;

  /// 換上之後這一條從哪裡接著寫（[SessionStream.adoptFull]）。
  final void Function(int sequence) adopt;

  /// 支援保留分層視窗狀態（`stillPartial`）的接續回呼；未提供而 [adopt] 本身支援該具名參數時亦會自動帶入。
  final void Function(int sequence, {bool stillPartial})? adoptWindow;

  /// 補不成、又有人在等：照以前的做法從頭重新接上（[SessionStream.loadAll]），回放到齊時呼叫 done。
  final void Function(VoidCallback done)? fallback;

  /// 換上了（畫面重畫）；`gap` 是補齊的那一份前面的輸出沒有保留（後端送了 gap）。
  final void Function(bool gap)? onCommitted;

  /// 看著這個會話停這麼久才在背景補齊：快速滑過的會話不下載整份回放。
  final Duration delay;

  /// 背景排程或未顯式傳入視窗上限時的預設回放視窗（回傳 null 代表抓取完整回放）。
  final ({int bytes, int lines})? Function()? windowLimits;

  /// 未顯式傳入 `maxLines` 時影子終端採用的列數上限。
  final int? Function()? windowMaxLines;

  Timer? _timer;
  FullReplay? _fetch;
  int? _activeTailBytes;
  int? _scheduledMaxLines;
  int? _scheduledTailBytes;
  int? _scheduledTailLines;
  var _scheduledExplicitTail = false;
  final _waiters = <VoidCallback>[];

  /// 上一次 [schedule] 時要不要補（補不成之後照它決定要不要再排）。
  var _wanted = false;

  /// 連著補不成幾次（補成了歸零）。
  var _failures = 0;

  /// 正在補。
  bool get busy => _fetch != null;

  /// 正在補齊完整歷史（L2，未帶 `tail` 限制）。
  bool get loadingFull => _fetch != null && _activeTailBytes == null;

  /// 每次畫完檢查：[wanted]（手機只看對話、看得到、在線、只拿了一段）就排上，停 [delay] 再開始（補不成過的照
  /// [retryDelay]）；[visible] 是 false（不看這個會話了）而且沒人在等時取消。
  void schedule({
    required bool wanted,
    required bool visible,
    int? maxLines,
    int? tailBytes,
    int? tailLines,
    bool explicitTail = false,
  }) {
    _wanted = wanted;
    _scheduledMaxLines = maxLines;
    _scheduledTailBytes = tailBytes;
    _scheduledTailLines = tailLines;
    _scheduledExplicitTail = explicitTail || tailBytes != null || tailLines != null;
    if (!visible && _waiters.isEmpty) {
      cancel();
      return;
    }
    if (!wanted || _fetch != null) {
      _clearTimer();
      return;
    }
    _arm(_failures > 0 ? retryDelay(_failures) : delay);
  }

  /// 開始補齊（已經在補就等它）；[done] 在換上之後呼叫（同一個 [done] 只記一次：畫面每畫一次都說一次「在等」也只算一個）。
  void start([VoidCallback? done, int? maxLines, int? tailBytes, int? tailLines]) => _begin(
    done: done,
    maxLines: maxLines,
    tailBytes: tailBytes,
    tailLines: tailLines,
    explicitTail: tailBytes != null || tailLines != null,
  );

  /// 以具名參數啟動分層回放補齊（L1 互動視窗或 L2 完整歷史）；若目前僅在補 L1 視窗而此次要求完整歷史，立即升級為完整抓取。
  void startWindow({
    VoidCallback? done,
    int? maxLines,
    int? tailBytes,
    int? tailLines,
  }) {
    if (_fetch != null && _activeTailBytes != null && tailBytes == null) {
      final keptWaiters = [..._waiters];
      final old = _fetch;
      _fetch = null;
      _activeTailBytes = null;
      old?.close();
      terminal.cancelShadow();
      _waiters
        ..clear()
        ..addAll(keptWaiters);
    }
    _begin(
      done: done,
      maxLines: maxLines,
      tailBytes: tailBytes,
      tailLines: tailLines,
      explicitTail: true,
    );
  }

  void _begin({
    VoidCallback? done,
    int? maxLines,
    int? tailBytes,
    int? tailLines,
    required bool explicitTail,
  }) {
    if (done != null && !_waiters.contains(done)) _waiters.add(done);
    if (_fetch != null) return;
    _clearTimer();
    final limits = explicitTail ? (tailBytes != null ? (bytes: tailBytes, lines: tailLines) : null) : windowLimits?.call();
    final reqBytes = limits?.bytes;
    final reqLines = limits?.lines;
    final shadowLines = maxLines ?? windowMaxLines?.call();
    _activeTailBytes = reqBytes;
    terminal.beginShadow(maxLines: shadowLines);
    var replayed = false;
    var gap = false;
    var hasOlder = false;
    var last = 0;
    late final FullReplay replay;
    bool current() => _fetch == replay;
    void commit() {
      if (!current() || !replayed || last < cursor()) return;
      if (!terminal.shadowSettled) {
        terminal.onShadowSettled = commit;
        return;
      }
      _fetch = null;
      _activeTailBytes = null;
      _failures = 0;
      replay.close();
      terminal.commitShadow();
      final adoptWithPartial = adoptWindow;
      if (adoptWithPartial != null) {
        adoptWithPartial(last, stillPartial: hasOlder);
      } else if (adopt case final void Function(int, {bool stillPartial}) fn) {
        fn(last, stillPartial: hasOlder);
      } else {
        adopt(last);
      }
      final waiters = [..._waiters];
      _waiters.clear();
      for (final waiter in waiters) {
        waiter();
      }
      onCommitted?.call(gap);
    }

    void handleSize(int cols, int rows) {
      if (current()) terminal.resizeShadow(cols, rows);
    }

    void handleFrame(int sequence, Uint8List data) {
      if (!current() || sequence <= last) return;
      last = sequence;
      terminal.writeShadow(data);
      commit();
    }

    void handleGap() {
      if (current()) gap = true;
    }

    void handleReplayed() {
      if (!current()) return;
      replayed = true;
      commit();
    }

    void handleFailed() {
      if (!current()) return;
      _fetch = null;
      _activeTailBytes = null;
      _failures++;
      terminal.cancelShadow();
      final waiters = [..._waiters];
      _waiters.clear();
      final fallback = this.fallback;
      if (waiters.isNotEmpty && fallback != null) {
        fallback(() {
          for (final waiter in waiters) {
            waiter();
          }
        });
        return;
      }
      if (_wanted) _arm(retryDelay(_failures));
    }

    final window = fetchWindow ?? (fetch is FetchWindow ? fetch as FetchWindow : null);
    if (window != null) {
      replay = window(
        tailBytes: reqBytes,
        tailLines: reqLines,
        onModes: (modes) {
          if (current()) terminal.applyShadowModes(modes);
        },
        onMeta: (older) {
          if (current()) hasOlder = older;
        },
        onSize: handleSize,
        onFrame: handleFrame,
        onGap: handleGap,
        onReplayed: handleReplayed,
        onFailed: handleFailed,
      );
    } else {
      replay = fetch(
        onSize: handleSize,
        onFrame: handleFrame,
        onGap: handleGap,
        onReplayed: handleReplayed,
        onFailed: handleFailed,
      );
    }
    _fetch = replay;
  }

  /// 不補了（不看這個會話、從頭重新接上、畫面收掉）。
  void cancel() {
    _clearTimer();
    final fetch = _fetch;
    _fetch = null;
    _activeTailBytes = null;
    fetch?.close();
    terminal.cancelShadow();
    _waiters.clear();
  }

  void _arm(Duration wait) {
    _timer ??= Timer(wait, () {
      _timer = null;
      _begin(
        maxLines: _scheduledMaxLines,
        tailBytes: _scheduledTailBytes,
        tailLines: _scheduledTailLines,
        explicitTail: _scheduledExplicitTail,
      );
    });
  }

  void _clearTimer() {
    _timer?.cancel();
    _timer = null;
  }
}
