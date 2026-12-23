// 送出後訊息還留在 CLI 的輸入框裡（CLI 沒收到回車）。對應 web/src/SessionView.tsx 的 unsent、unsentShown、watchUnsent
// 與管它們的兩個 effect：送出 4 秒後還沒出現在對話裡、CLI 也沒在工作，而且終端的輸入框裡確實還是這則訊息，才在輸入卡上方
// 說一聲（附一顆「按回车送出」，你按了才送回車，不替你決定）；之後每 2 秒再看一次，送出了（或在終端裡清掉了）就收起。
// 只照對話與忙閒推測時，訊息已經送出卻常常誤報，而且提示一直留著。CLI 在工作或在等你選擇、會話不在跑時不再追。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../logic/steer.dart';
import '../logic/transcript.dart';
import '../logic/unsent.dart';

/// 送出後這麼久還沒出現在對話裡、CLI 也沒在工作，就看終端的輸入框裡是不是還是這則訊息（網頁端的 UNSENT_MS）。
const unsentDelay = Duration(seconds: 4);

/// 提示出現之後，每隔這麼久再看一次輸入框（網頁端的 UNSENT_RECHECK_MS）。
const unsentRecheck = Duration(seconds: 2);

class UnsentWatch extends ChangeNotifier {
  UnsentWatch({required this.read});

  /// 讀終端現在的畫面（自動折行的列接回一行，見 SessionTerminal.lines）；讀不到時是 null。
  final List<String>? Function() read;

  PendingSteer? _pending;
  String _agent = '';
  var _shown = false;
  Timer? _timer;

  /// 最近一次給的 CLI 與會話的狀態（還沒給過是 null，先不計時）。
  ({bool working, bool waiting, bool running})? _inputs;

  /// 上一次排定時的狀態（網頁端那個 effect 的依賴：unsent、unsentShown、working、cliState、running），變了才重新計時。
  Object? _armed;
  var _disposed = false;

  /// 在追的那一則（還沒出現在對話裡）。
  PendingSteer? get pending => _pending;

  /// 輸入框裡確實還是這則訊息：輸入卡上方的提示出現了。
  bool get shown => _pending != null && _shown;

  /// 剛送出一則（按了回車的）：[items] 是送出當下的紀錄。
  void watch(String text, List<Item> items, {required String agent}) {
    _agent = agent;
    _shown = false;
    _pending = pendingSteer(withoutObjects(text), items);
    _arm();
    notifyListeners();
  }

  /// 紀錄更新了：出現在對話裡就不再追。
  void items(List<Item> items) {
    final pending = _pending;
    if (pending != null && landed(pending, items)) clear();
  }

  /// 這一刻 CLI 在不在工作、在不在等你選擇、會話在不在跑（會話畫面每次畫的時候給；只排計時器，不在畫的途中通知）。
  void state({required bool working, required bool waiting, required bool running}) {
    _inputs = (working: working, waiting: waiting, running: running);
    _arm();
  }

  /// 照在追的那一則、提示出現了沒有與最近的狀態排計時器（網頁端那個 effect）；跟上一次一樣就不動。
  void _arm() {
    final inputs = _inputs;
    if (inputs == null || _disposed) return;
    final pending = _pending;
    final key = (pending, _shown, inputs);
    if (key == _armed) return;
    _armed = key;
    _timer?.cancel();
    _timer = null;
    if (pending == null) return;
    // CLI 在工作或在等你選擇：已經收到了，或交給它自己處理（提示出現之後也一樣）。
    if (inputs.working || inputs.waiting || !inputs.running) {
      _timer = Timer(Duration.zero, clear);
      return;
    }
    _timer = _shown ? Timer.periodic(unsentRecheck, (_) => _check()) : Timer(unsentDelay, _check);
  }

  void _check() {
    final pending = _pending;
    if (_disposed || pending == null) return;
    final screen = read();
    // 讀不到輸入框（畫面上是選單、別的畫面）就不提醒：不確定的不說。
    if (screen != null && stillInInput(_agent, screen, pending.text)) {
      if (_shown) return;
      _shown = true;
      _arm();
      notifyListeners();
    } else {
      clear();
    }
  }

  /// 按了「按回车送出」：先收起提示，4 秒後再看一次。
  void hide() {
    if (!_shown) return;
    _shown = false;
    _arm();
    notifyListeners();
  }

  /// 不再追（出現在對話裡、關掉提示、CLI 收到了）。
  void clear() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = null;
    if (_pending == null && !_shown) return;
    _pending = null;
    _shown = false;
    _arm();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
