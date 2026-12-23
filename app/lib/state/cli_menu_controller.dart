// 在背景操作 CLI 自己的選單（Codex 的 /model、/permissions，Claude Code 換模型時的確認…）。對應 web/src/useCliMenu.ts：
// - start：送出命令，從終端畫面讀出選單，交給選項選單列出；點選時按方向鍵把 CLI 的游標移過去、讀畫面確認位置
//   之後再按回車（或 s 只套用本會話）。
// - auto：在背景替你走完一串選單（每一層由 pick 挑），挑不出來或 CLI 沒照預期反應時停在那一層、寫明原因。
// - adopt：接手 CLI 自己開的選單（換模型時的確認），列在等你的卡片上。
// - cancel：收起時按 Esc 退出 CLI 的選單（接手的選單不按，那等於拒絕）。
// - answerQuestions：替你回答 CLI 正在終端裡問的題目（Codex 的 request_user_input，答案在等你的卡片上寫）。
// - rewind：回到某一輪之前（CLI 的訊息清單，Claude Code 的 /rewind）：打開清單、按方向鍵把游標移到那則提問，回車後把 CLI 的
//   動作選單（恢復代碼和對話、只恢復對話…）交出去列出；收起時先退出動作選單、再關掉清單。
// 讀不到選單時交給 onFallback（改到終端裡操作）。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../logic/cli_menu.dart';

/// 操作終端用的介面：讀畫面、送按鍵、送斜杠命令。
abstract class MenuIO {
  List<String> screen();

  /// 讀選單用的畫面（終端自動折行的列接回一行）；沒有時用 [screen]。
  List<String> lines() => screen();
  Future<void> send(String data);

  /// 送出斜杠命令（粘貼加回車），不切換畫面；傳回有沒有送出去。
  Future<bool> command(String text);
  bool applicationCursor();

  /// 終端畫面變更事件來源（提供時以事件驅動同步選單，省略時降級為 350ms 定期掃描）。
  Listenable? get changes => null;
}

/// CLI 自己開的選單（換模型時的確認、權限）：沒有送任何命令，是接手畫面上現成的選單。
const adoptedCommand = 'adopted';

/// 回到某一輪之前的選單（狀態的 command 寫這個，不是送給 CLI 的命令；網頁端的 REWIND）。
const rewindCommand = 'rewind';

/// 回到某一輪之前：CLI 打開訊息清單的命令，與讀清單上游標那一列的方法（見適配器的 `rewind`）。
typedef RewindList = ({String command, ({int row, String text})? Function(List<String> screen) cursor});

/// 回到某一輪之前：在訊息清單裡要找的那則提問；後面、前面各還有幾則文字一模一樣的（從清單底部往上找、從頂部往下找時
/// 要跳過）。
typedef RewindTarget = ({String prompt, int later, int earlier});

/// 替你在終端回答的一題（見 [CliMenuController.answerQuestions]）：選 `label` 那一項；寫了 `note` 的選「None of the
/// above」並把它寫進說明；兩個都沒有是不回答（也選「None of the above」）。
typedef QuestionAnswer = ({String? label, String? note});

final _noneOfAbove = RegExp(r'^none of the above$', caseSensitive: false);
final _spaces = RegExp(r'\s+');
final _lineBreak = RegExp(r'\s*\n\s*');

bool _sameLabel(String a, String b) =>
    a.replaceAll(_spaces, ' ').trim().toLowerCase() == b.replaceAll(_spaces, ' ').trim().toLowerCase();

sealed class MenuState {
  const MenuState(this.command);

  final String command;
}

/// 送出命令、等選單出現。
class MenuOpening extends MenuState {
  const MenuOpening(super.command, {this.auto = false});

  /// 在背景替你選（不打開選單）。
  final bool auto;
}

class MenuOpen extends MenuState {
  const MenuOpen(super.command, {required this.menu, required this.path, required this.session, this.busy, this.error});

  final CliMenu menu;

  /// 已經選過的幾層。
  final List<MenuStep> path;

  /// 這一層可以只套用本會話（按 s）。CLI 只在游標停在支援的項目時才提示，同一層出現過就記住，開關不跟著游標閃。
  final bool session;

  /// 正在選的那一項的編號。
  final int? busy;
  final String? error;

  MenuOpen copyWith({CliMenu? menu, bool? session, int? Function()? busy, String? Function()? error}) => MenuOpen(
    command,
    menu: menu ?? this.menu,
    path: path,
    session: session ?? this.session,
    busy: busy == null ? this.busy : busy(),
    error: error == null ? this.error : error(),
  );
}

/// 畫面安靜多久才同步開著的選單（尾端防抖）。
const menuSettle = Duration(milliseconds: 120);

/// 接手的選單：畫面一直在變時，從第一次變化起最多等多久就同步一次。
const menuMaxWait = Duration(milliseconds: 400);

/// 每隔一小段時間檢查一次，直到有結果或逾時（網頁端的 poll）。時間照 `clock`（測試在假時間裡跑，不受機器負載影響）。
Future<T?> poll<T>(T? Function() probe, Duration timeout, {Duration every = const Duration(milliseconds: 50)}) async {
  final end = clock.now().add(timeout);
  for (;;) {
    final value = probe();
    if (value != null && value != false) return value;
    if (clock.now().isAfter(end)) return null;
    await Future<void>.delayed(every);
  }
}

class CliMenuController extends ChangeNotifier {
  CliMenuController(this.io, {required this.onFallback, required this.onDone, this.readMenu = parseMenu});

  final MenuIO io;
  final CliMenu? Function(List<String> lines) readMenu;

  /// 讀不到選單：改到終端裡操作；`reason` 是給使用者看的原因，沒有時用一般的說法。
  final void Function(String command, String? reason) onFallback;

  /// 走完了（選單從畫面上消失）。
  final void Function(List<MenuStep> path, String command) onDone;

  MenuState? _state;
  MenuState? get state => _state;

  /// 正在送按鍵時暫停背景同步；每次開關選單換一代，過期的流程自己結束。
  var _driving = false;
  var _generation = 0;
  Timer? _sync;
  Timer? _debounce;

  /// 連續輸出時的最長等待：防抖每次變化都重設，CLI 每 96 ms 左右畫一框時會一直延後；從第一次變化起最多等這麼久
  /// 就同步一次，接手的選單不會被連續輸出撐著放不掉。
  Timer? _maxWait;
  Timer? _recheck;
  var _watchingChanges = false;
  var _misses = 0;
  var _disposed = false;

  void _set(MenuState? next) {
    if (_disposed) return;
    final wasOpen = _state is MenuOpen;
    _state = next;
    final open = next is MenuOpen;
    if (open != wasOpen) _follow(open);
    notifyListeners();
  }

  CliMenu? _read() => readMenu(io.lines());

  void _syncOnce({required bool eventDriven}) {
    final current = _state;
    if (_disposed || _driving || current is! MenuOpen || current.busy != null) return;
    final menu = _read();
    final adopted = current.command == adoptedCommand;
    final limit = adopted ? 3 : 2;
    if (menu == null) {
      if (++_misses >= limit) {
        _recheck?.cancel();
        _recheck = null;
        _set(null);
      } else if (eventDriven) {
        _recheck?.cancel();
        _recheck = Timer(const Duration(milliseconds: 250), () => _syncOnce(eventDriven: true));
      }
      return;
    }
    _misses = 0;
    _recheck?.cancel();
    _recheck = null;
    final sameKey = menuKey(menu) == menuKey(current.menu);
    final same =
        sameKey &&
        menu.textInput == current.menu.textInput &&
        menu.multiSelect == current.menu.multiSelect &&
        menu.items.length == current.menu.items.length &&
        [
          for (final (index, item) in menu.items.indexed)
            item.current == current.menu.items[index].current && item.checked == current.menu.items[index].checked,
        ].every((equal) => equal);
    if (same) return;
    _set(
      current.copyWith(
        menu: menu,
        session: sameKey ? current.session || menu.sessionOnly : menu.sessionOnly,
        error: adopted ? () => null : null,
      ),
    );
  }

  void _onTerminalChange() {
    if (_disposed || _driving || _state is! MenuOpen) return;
    // 讀不到時排的複查（_recheck）不因畫面變化取消：連續輸出期間照樣會再讀一次。
    void fire() {
      _debounce?.cancel();
      _debounce = null;
      _maxWait?.cancel();
      _maxWait = null;
      _syncOnce(eventDriven: true);
    }

    _debounce?.cancel();
    _debounce = Timer(menuSettle, fire);
    // 最長等待只給接手的選單（CLI 選了之後接著輸出，防抖一直被延後）；你自己打開的選單照舊等畫面安靜才讀，不會在重畫途中
    // 讀到「沒有選單」而被收起。
    if ((_state as MenuOpen).command == adoptedCommand) _maxWait ??= Timer(menuMaxWait, fire);
  }

  /// 選單開著時持續同步：優先監聽終端畫面變更事件（無輸出零掃描）；無事件來源時降級 350ms 輪詢。
  void _follow(bool open) {
    _sync?.cancel();
    _sync = null;
    _debounce?.cancel();
    _debounce = null;
    _maxWait?.cancel();
    _maxWait = null;
    _recheck?.cancel();
    _recheck = null;
    final changes = io.changes;
    if (_watchingChanges && changes != null) {
      changes.removeListener(_onTerminalChange);
      _watchingChanges = false;
    }
    if (!open) return;
    _misses = 0;
    if (changes != null) {
      changes.addListener(_onTerminalChange);
      _watchingChanges = true;
      return;
    }
    _sync = Timer.periodic(const Duration(milliseconds: 350), (_) => _syncOnce(eventDriven: false));
  }

  /// 送出命令、打開選單（例如「其他模型…」的 /model）。
  Future<void> start(String command) async {
    if (_driving) return;
    final run = ++_generation;
    _driving = true;
    try {
      // CLI 已經開著選單時不再送命令（字會被當成選單的按鍵），直接顯示這個選單。
      final existing = _read();
      if (existing != null) {
        _set(MenuOpen(command, menu: existing, path: const [], session: existing.sessionOnly));
        return;
      }
      _set(MenuOpening(command));
      final sent = await io.command(command);
      if (run != _generation) return;
      if (!sent) {
        _set(null);
        return;
      }
      final menu = await poll(_read, const Duration(seconds: 4));
      if (run != _generation) {
        // 已經收起，選單卻剛出現：替你關掉。
        if (menu != null) await io.send('\x1b');
        return;
      }
      if (menu == null) {
        _set(null);
        onFallback(command, null);
        return;
      }
      _set(MenuOpen(command, menu: menu, path: const [], session: menu.sessionOnly));
    } finally {
      if (run == _generation) _driving = false;
    }
  }

  String _arrow(bool down) {
    final app = io.applicationCursor();
    return down ? (app ? '\x1bOB' : '\x1b[B') : (app ? '\x1bOA' : '\x1b[A');
  }

  /// 按方向鍵把 CLI 的游標移到 `from` 這一層的 `item`（每按完都讀畫面確認）。傳回游標停在那一項時的畫面；
  /// 換了一代（被收起）時傳回 null。
  Future<CliMenu?> _moveTo(CliMenu from, MenuItem item, int run) async {
    final key = menuKey(from);
    var menu = _read();
    for (var attempt = 0; attempt < 3; attempt++) {
      if (menu == null || menuKey(menu) != key) throw const MenuError('CLI 的菜单已经变了，请重新选择');
      final at = selectedItem(menu)!.number;
      if (at == item.number) break;
      final arrow = _arrow(item.number > at);
      for (var step = (item.number - at).abs(); step > 0; step--) {
        await io.send(arrow);
        if (step > 1) await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      menu =
          await poll(() {
            final moved = _read();
            return moved != null && selectedItem(moved)?.number == item.number ? moved : null;
          }, const Duration(milliseconds: 1500)) ??
          _read();
    }
    if (run != _generation) return null;
    if (menu == null || selectedItem(menu)?.number != item.number) {
      throw const MenuError('没能选中这一项，可以到终端里操作');
    }
    return menu;
  }

  /// 等 `key` 這一層關閉：換成下一層選單，或選單整個收起（連續 0.35 秒讀不到才算）。換了一代時傳回 null；
  /// CLI 沒反應時丟出原因。
  Future<({CliMenu? menu})?> _settled(String key, int run) async {
    DateTime? gone;
    final next = await poll<({CliMenu? menu})>(
      () {
        final after = _read();
        if (after != null) {
          gone = null;
          return menuKey(after) != key ? (menu: after) : null;
        }
        gone ??= clock.now();
        return clock.now().difference(gone!) >= const Duration(milliseconds: 350) ? (menu: null) : null;
      },
      const Duration(seconds: 5),
      every: const Duration(milliseconds: 70),
    );
    if (run != _generation) return null;
    if (next == null) throw const MenuError('CLI 没有反应，可以到终端里看看');
    return next;
  }

  /// 選 `from` 這一層的某一項：游標移過去後按回車（或 s 只套用本會話），等這一層換成下一層或整個收起。
  Future<({CliMenu? menu})?> _press(CliMenu from, MenuItem item, bool sessionOnly, int run) async {
    final menu = await _moveTo(from, item, run);
    if (menu == null) return null;
    // 只有這一項支援「只套用本會話」時才按 s（開下一層的項目不接受 s）；提示跟著游標變，看游標停在這一項時的。
    await io.send(sessionOnly && menu.sessionOnly ? 's' : '\r');
    return _settled(menuKey(from), run);
  }

  /// 在選單裡選了一項（使用者點的）。
  Future<void> choose(MenuItem item, bool sessionOnly) async {
    final current = _state;
    if (_driving || current is! MenuOpen) return;
    final run = _generation;
    _driving = true;
    _set(current.copyWith(busy: () => item.number, error: () => null));
    try {
      final next = await _press(current.menu, item, sessionOnly, run);
      if (next == null) return;
      final path = [...current.path, MenuStep(title: current.menu.title, label: item.label)];
      if (next.menu case final menu?) {
        _set(MenuOpen(current.command, menu: menu, path: path, session: menu.sessionOnly));
      } else {
        // /rewind 選了「Never mind」會回到訊息清單：替你關掉。
        if (current.command == rewindCommand) await _closeRewindList();
        _set(null);
        onDone(path, current.command);
      }
    } on MenuError catch (error) {
      if (run != _generation) return;
      final menu = _read();
      final now = _state;
      if (now is MenuOpen) _set(now.copyWith(menu: menu, busy: () => null, error: () => error.message));
    } finally {
      if (run == _generation) _driving = false;
    }
  }

  /// 多選提問切換某一項的勾選狀態（移到那一項按空白鍵，等 `[ ]` / `[x]` 翻轉）。
  Future<void> toggle(MenuItem item) async {
    final current = _state;
    if (_driving || current is! MenuOpen) return;
    final run = _generation;
    _driving = true;
    _set(current.copyWith(busy: () => item.number, error: () => null));
    try {
      final menu = await _moveTo(current.menu, item, run);
      if (menu == null) return;
      final before = menu.items.where((entry) => entry.number == item.number).firstOrNull?.checked;
      await io.send(' ');
      final updated = await poll(() {
        final next = _read();
        if (next == null) return null;
        if (menuKey(next) != menuKey(menu)) return next;
        final after = next.items.where((entry) => entry.number == item.number).firstOrNull?.checked;
        return after != before ? next : null;
      }, const Duration(milliseconds: 1500));
      if (run != _generation) return;
      final now = _state;
      if (now is MenuOpen) {
        _set(
          now.copyWith(
            menu: updated ?? _read() ?? now.menu,
            busy: () => null,
            error: () => updated == null ? '没能切换勾选状态，请重试或到终端里操作' : null,
          ),
        );
      }
    } on MenuError catch (error) {
      if (run != _generation) return;
      final now = _state;
      if (now is MenuOpen) _set(now.copyWith(menu: _read(), busy: () => null, error: () => error.message));
    } finally {
      if (run == _generation) _driving = false;
    }
  }

  /// 多選提問送出已勾選的答案（按回車，等待進入下一題或關閉）。
  Future<void> submit() async {
    final current = _state;
    if (_driving || current is! MenuOpen) return;
    final run = _generation;
    _driving = true;
    _set(current.copyWith(busy: () => -1, error: () => null));
    try {
      await io.send('\r');
      final next = await _settled(menuKey(current.menu), run);
      if (next == null) return;
      final chosen = [
        for (final item in current.menu.items)
          if (item.checked == true) item.label,
      ];
      final label = chosen.isEmpty ? '已提交' : chosen.join('、');
      final path = [...current.path, MenuStep(title: current.menu.title, label: label)];
      if (next.menu case final menu?) {
        _set(MenuOpen(current.command, menu: menu, path: path, session: menu.sessionOnly));
      } else {
        _set(null);
        onDone(path, current.command);
      }
    } on MenuError catch (error) {
      if (run != _generation) return;
      final now = _state;
      if (now is MenuOpen) _set(now.copyWith(menu: _read(), busy: () => null, error: () => error.message));
    } finally {
      if (run == _generation) _driving = false;
    }
  }

  /// 提問卡片的自訂文字回答（`Write-in...` / `Your answer:`）：若尚在選項清單先進入 Write-in，再輸入單行文字並按回車。
  Future<void> writeIn(String text, {MenuItem? trigger}) async {
    final current = _state;
    final cleanText = text.replaceAll(_lineBreak, ' ').trim();
    if (_driving || current is! MenuOpen || cleanText.isEmpty) return;
    final run = _generation;
    _driving = true;
    _set(current.copyWith(busy: () => trigger?.number ?? -2, error: () => null));
    try {
      var active = current.menu;
      if (!active.textInput) {
        final item = trigger ?? active.items.where((entry) => entry.writeIn).firstOrNull;
        if (item == null) throw const MenuError('未找到自定义回答入口，请到终端里回答');
        final moved = await _moveTo(active, item, run);
        if (moved == null) return;
        await io.send('\r');
        final entered = await poll(() {
          final next = _read();
          return next != null && next.textInput ? next : null;
        }, const Duration(seconds: 2));
        if (run != _generation) return;
        if (entered == null) throw const MenuError('没能进入自定义回答输入框，请到终端里回答');
        active = entered;
      }
      await io.send(cleanText);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      await io.send('\r');
      final next = await _settled(menuKey(active), run);
      if (next == null) return;
      final path = [...current.path, MenuStep(title: current.menu.title, label: cleanText)];
      if (next.menu case final menu?) {
        _set(MenuOpen(current.command, menu: menu, path: path, session: menu.sessionOnly));
      } else {
        _set(null);
        onDone(path, current.command);
      }
    } on MenuError catch (error) {
      if (run != _generation) return;
      final now = _state;
      if (now is MenuOpen) _set(now.copyWith(menu: _read(), busy: () => null, error: () => error.message));
    } finally {
      if (run == _generation) _driving = false;
    }
  }

  /// 跳過提問或從自由輸入返回選項清單（按 Esc）。
  Future<void> skip() async {
    final current = _state;
    if (_driving || current is! MenuOpen) return;
    final run = _generation;
    _driving = true;
    _set(current.copyWith(busy: () => -3, error: () => null));
    try {
      await io.send('\x1b');
      final next = await _settled(menuKey(current.menu), run);
      if (next == null) return;
      if (next.menu case final menu?) {
        _set(MenuOpen(current.command, menu: menu, path: current.path, session: menu.sessionOnly));
      } else {
        _set(null);
        onDone([...current.path, MenuStep(title: current.menu.title, label: '已跳过')], current.command);
      }
    } on MenuError catch (error) {
      if (run != _generation) return;
      final now = _state;
      if (now is MenuOpen) _set(now.copyWith(menu: _read(), busy: () => null, error: () => error.message));
    } finally {
      if (run == _generation) _driving = false;
    }
  }

  /// 按 Esc 退出 CLI 的選單，多層選單一層一層退（最多四層）。
  Future<void> _escapeMenus() async {
    for (var level = 0; level < 4; level++) {
      final menu = _read();
      if (menu == null) break;
      await io.send('\x1b');
      final key = menuKey(menu);
      await poll(() {
        final after = _read();
        return after == null || menuKey(after) != key ? true : null;
      }, const Duration(milliseconds: 1200));
    }
  }

  /// 在背景替你走完一串選單（例如 Codex 換推理強度：/model → 現在的模型 → 那一級），不打開選單：每一層由
  /// `pick` 挑要選的項目，照樣一步一步讀畫面確認。挑不出來、或 CLI 沒照預期反應時，打開選單停在那一層、
  /// 寫明原因，讓你自己選（或收起）。
  Future<void> auto(String command, MenuItem? Function(CliMenu menu) pick, bool sessionOnly, {String? filter}) async {
    if (_driving) return;
    final run = ++_generation;
    _driving = true;
    final path = <MenuStep>[];
    CliMenu? menu;
    void handOver(CliMenu shown, String error) =>
        _set(MenuOpen(command, menu: shown, path: [...path], session: shown.sessionOnly, error: error));
    try {
      // CLI 已經開著選單：不送命令（字會被當成選單的按鍵），交給你。
      menu = _read();
      if (menu != null) {
        handOver(menu, 'CLI 正开着菜单，请先在这里选好或收起');
        return;
      }
      _set(MenuOpening(command, auto: true));
      final sent = await io.command(command);
      if (!sent) {
        if (run == _generation) _set(null);
        return;
      }
      menu = await poll(_read, const Duration(seconds: 4));
      // 走到一半被收起（換了會話、改到終端）：退出 CLI 的選單，不留一半在那裡。
      if (run != _generation) {
        await _escapeMenus();
        return;
      }
      if (menu == null) {
        _set(null);
        onFallback(command, null);
        return;
      }
      if (filter != null && filter.isNotEmpty) {
        final previous = menuKey(menu);
        await io.send(filter);
        String? stableKey;
        DateTime? stableSince;
        menu = await poll(() {
          final next = _read();
          if (next == null || (menuKey(next) == previous && !next.subtitle.contains(filter)) || pick(next) == null) {
            stableKey = null;
            stableSince = null;
            return null;
          }
          // 原生搜尋逐段清除舊列、畫新列；同一份清單與游標穩定後才確認，避免將中間畫面當成結果。
          final key = '${menuKey(next)}\n${selectedItem(next)?.number}';
          if (key != stableKey) {
            stableKey = key;
            stableSince = clock.now();
            return null;
          }
          return clock.now().difference(stableSince!) >= const Duration(milliseconds: 180) ? next : null;
        }, const Duration(seconds: 3));
        if (run != _generation) {
          await _escapeMenus();
          return;
        }
        if (menu == null) throw const MenuError('未找到选中的模型，请在原生菜单中确认');
      }
      for (var level = 0; level < 4; level++) {
        final item = pick(menu!);
        if (item == null) break;
        final next = await _press(menu, item, sessionOnly, run);
        if (next == null) {
          await _escapeMenus();
          return;
        }
        path.add(MenuStep(title: menu.title, label: item.label));
        if (next.menu == null) {
          _set(null);
          onDone([...path], command);
          return;
        }
        menu = next.menu;
      }
      handOver(menu!, '没能自动选好，请在这里选择');
    } on MenuError catch (error) {
      if (run != _generation) return;
      final shown = _read() ?? menu;
      if (shown != null) {
        handOver(shown, error.message);
      } else {
        _set(null);
        onFallback(command, error.message);
      }
    } finally {
      if (run == _generation) _driving = false;
    }
  }

  /// 你收起選單：按 Esc 退出 CLI 的選單（多層選單一層一層退）。接手的選單只收起，CLI 的選單留著。回到某一輪之前的：正在
  /// 清單裡找那一輪、或動作選單開著，先退出動作選單，再關掉訊息清單。
  Future<void> cancel() async {
    final current = _state;
    _generation++;
    _driving = false;
    _set(null);
    if (current == null || current.command == adoptedCommand) return;
    if (current.command == rewindCommand) {
      if (current is MenuOpen && _read() != null) {
        await io.send('\x1b');
        await poll(() => _read() == null ? true : null, const Duration(milliseconds: 1200));
      }
      await _closeRewindList();
      return;
    }
    if (current is! MenuOpen) return;
    await _escapeMenus();
  }

  /// 回退的訊息清單（沒有編號，讀不成選單）：最近一次打開的是哪一種。
  RewindList? _rewindList;

  /// 關掉回退的訊息清單：按 Esc，最多三次。
  Future<void> _closeRewindList() async {
    final cursor = _rewindList?.cursor;
    if (cursor == null) return;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (cursor(io.screen()) == null) return;
      await io.send('\x1b');
      await poll(() => cursor(io.screen()) == null ? true : null, const Duration(seconds: 1));
    }
  }

  /// 回到某一輪之前：打開 CLI 的訊息清單（Claude Code 的 /rewind，見適配器的 `rewind`），按方向鍵把游標移到那則提問
  /// （每按一次就讀畫面確認，不靠位置推算），回車後把 CLI 的動作選單（恢復代碼和對話、只恢復對話…）交出去列出。找不到
  /// 那一輪時清單留著，改到終端裡讓你自己選（onFallback 寫明原因）。
  Future<void> rewind(RewindTarget target, RewindList spec) async {
    if (_driving) return;
    final run = ++_generation;
    _driving = true;
    _rewindList = spec;
    final cursorOf = spec.cursor;
    List<String> screen() => io.screen();
    void fallback(String reason) {
      _set(null);
      onFallback(rewindCommand, reason);
    }

    try {
      if (_read() != null || cursorOf(screen()) != null) {
        fallback('CLI 正开着别的菜单，已切到终端，请先关掉它');
        return;
      }
      _set(const MenuOpening(rewindCommand));
      if (!await io.command(spec.command)) {
        if (run == _generation) _set(null);
        return;
      }
      var cursor = await poll(() => cursorOf(screen()), const Duration(seconds: 4));
      if (run != _generation) return;
      if (cursor == null) {
        fallback('没读到 ${spec.command} 的列表，已切到终端，请在终端里选择');
        return;
      }
      // 清單由舊到新、游標從最新的開始：往上找；到頂了還沒找到就從頂部往下找一次。
      var up = true;
      var skip = target.later;
      var found = false;
      for (var presses = 0; presses < 300; presses++) {
        if (run != _generation) return;
        if (showsPrompt(cursor!.text, target.prompt)) {
          if (skip == 0) {
            found = true;
            break;
          }
          skip--;
        }
        final before = screen().join('\n');
        await io.send(_arrow(!up));
        final moved = await poll(() {
          final now = screen();
          return now.join('\n') == before ? null : cursorOf(now);
        }, const Duration(milliseconds: 700));
        if (moved != null) {
          // 等這一幀畫完再讀，免得讀到畫到一半的清單。
          await Future<void>.delayed(const Duration(milliseconds: 40));
          cursor = cursorOf(screen()) ?? moved;
          continue;
        }
        if (cursorOf(screen()) == null) {
          fallback('${spec.command} 的列表不见了，已切到终端');
          return;
        }
        if (!up) break;
        up = false;
        skip = target.earlier;
      }
      if (run != _generation) return;
      if (!found) {
        fallback('没在 ${spec.command} 的列表里认出这一轮，已切到终端，请手动选择');
        return;
      }
      final list = _read();
      await io.send('\r');
      final menu = await poll(() {
        final next = _read();
        return next != null && (list == null || menuKey(next) != menuKey(list)) ? next : null;
      }, const Duration(seconds: 3));
      if (run != _generation) return;
      if (menu == null) {
        fallback('已在 ${spec.command} 里选中这一轮，请在终端里选择要恢复什么');
        return;
      }
      _set(
        MenuOpen(
          rewindCommand,
          menu: menu,
          path: [MenuStep(title: 'Rewind', label: target.prompt)],
          session: false,
        ),
      );
    } finally {
      if (run == _generation) _driving = false;
    }
  }

  /// 替你回答 CLI 正在終端裡問的題目（Codex 的 request_user_input，等你的卡片上的提問）：一題一題讀畫面上的選項，
  /// 選那一項按回車；寫了說明的（`note`）或不回答的（`label`、`note` 都沒有）選「None of the above」，有說明時按 Tab
  /// 寫進說明再按回車。讀不到、對不上時丟出 [MenuError]；換了一代（被收起）時傳回 false。
  Future<bool> answerQuestions(List<QuestionAnswer> answers) async {
    if (_driving) throw const MenuError('正在操作 CLI 的菜单，请稍候再回答');
    final run = ++_generation;
    _driving = true;
    try {
      for (final answer in answers) {
        final menu = await poll(_read, const Duration(seconds: 3));
        if (run != _generation) return false;
        if (menu == null) throw const MenuError('没读到 CLI 的提问，请到终端里回答');
        final label = answer.label;
        final item = label != null
            ? menu.items.where((entry) => _sameLabel(entry.label, label)).firstOrNull
            : menu.items.where((entry) => _noneOfAbove.hasMatch(entry.label)).firstOrNull;
        if (item == null) throw MenuError('提问里没有这一项：${label ?? 'None of the above'}');
        final note = answer.note;
        if (note == null) {
          if (await _press(menu, item, false, run) == null) return false;
          continue;
        }
        if (await _moveTo(menu, item, run) == null) return false;
        await io.send('\t');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        // 說明是一行（換行在 CLI 裡就是送出）。
        await io.send(note.replaceAll(_lineBreak, ' '));
        await Future<void>.delayed(const Duration(milliseconds: 150));
        await io.send('\r');
        if (await _settled(menuKey(menu), run) == null) return false;
      }
      return true;
    } finally {
      if (run == _generation) _driving = false;
    }
  }

  /// 接手畫面上現成的選單（CLI 自己開的）；畫面上沒有選單、或正在操作別的選單時傳回 false。
  bool adopt() {
    if (_driving || _state != null) return false;
    final menu = _read();
    if (menu == null) return false;
    _generation++;
    _set(MenuOpen(adoptedCommand, menu: menu, path: const [], session: menu.sessionOnly));
    return true;
  }

  /// 改到終端裡操作：收起，但不關掉 CLI 的選單。
  void release() {
    _generation++;
    _driving = false;
    _set(null);
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _follow(false);
    super.dispose();
  }
}

/// CLI 沒照預期反應的原因（給你看的字）。
class MenuError implements Exception {
  const MenuError(this.message);

  final String message;

  @override
  String toString() => message;
}
