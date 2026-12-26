// 會話的終端畫面：跟 PTY 同大小的一份終端，收會話串流的輸出。對應網頁端 web/src/Terminal.tsx（網頁端一直留著一個照 PTY
// 大小的 xterm.js，對話視圖也是）。用途：
// - 終端畫面（pages/session/terminal_view.dart）畫這一份。
// - 讀 CLI 的畫面：Claude Code 最下面那一列寫著審批模式，CLI 自己的選單（/model、/permissions、切換模型的確認）照畫面
//   一層一層選（見 logic/cli_menu.dart）。
// 終端對查詢（游標位置、裝置屬性）的回答：只有接上之後新來的輸出（不是回放）才回答，交給 [onReply]（會話畫面在握著輸入權
// 時送回 PTY，跟網頁端 xterm.js 的 disableStdin 一樣：回放裡的歷史查詢不再回答）。
// 在背景補齊完整的回放（影子終端，見 [SessionTerminal.beginShadow]）：寫進另一份、分小段解析，好了一次換上；看得到的畫面
// 與讀選單的照舊用這一份，不經過清空、重畫到一半的樣子。影子終端的大小照補齊那一條連線收到的 PTY 大小
// （[SessionTerminal.resizeShadow]，排在先寫進去的輸出後面），不跟著這一份改：兩條連線收到改大小的時刻跟各自的輸出
// 對得上，跟另一條的輸出對不上。
//
// xterm 套件（4.0.0）跟 xterm.js 不一樣、這裡補上的地方（[_TapTerminal]）：
// - 寬字元（中文）寫在最後一欄時：xterm.js 把它整個換到下一列、最後一欄留空；套件會寫進最後一欄、在下一列開頭多寫一格空的，
//   整列錯開一格。這裡先在最後一欄寫一個空白，寬字元就照常換到下一列。
// - 不佔格子的字（組合用的附加符號、表情的變體選擇符、零寬連接符）：xterm.js 併進前一格；套件把它當成一格寫下去，後面的字
//   全部往右錯一格。這裡不寫（畫面上少了附加符號，位置跟 CLI 算的一樣）。
// - 控制字元（C0、DEL、C1）裡解析器沒處理的：套件會當成字寫進格子，這裡略過（xterm.js 也略過）。
// - 不完整的 SGR（`ESC[38m` 這類，後面少了參數）會讓套件的解析器丟出例外：接住，接著解析後面的。
// - 對查詢的回答：游標位置照 xterm.js 從 1 起算（套件從 0 起算），裝置屬性照 xterm.js 的寫法，xterm.js 預設不回答的不回答。
// - 帶前綴的 CSI 結尾是 m 的（`ESC[>4;2m`：xterm 的 modifyOtherKeys，Claude Code 一啟動就送）：套件不看前綴，當成 SGR，
//   之後的字全變成底線、淡色。這裡先拿掉（xterm.js 認得它、不影響畫面）；切在兩段輸出之間的先留著，跟下一段接起來再看。
// - 改大小時主畫面怎麼重排：照 xterm.js（state/terminal_reflow.dart；游標所在的那一行不動、游標跟著內容走）。
// - 游標什麼時候開始畫：照 xterm.js 的 isCursorInitialized（[SessionTerminal.cursorShown]）。
// - 同步更新（DEC 2026）：標記之間的輸出先保留，結束後一次解析；鍵盤重排或游標閃爍也不會讀到清屏的中間畫面。
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

import 'terminal_reflow.dart';

/// 對話分頁輕量終端歷史列數上限（L0：僅保留底部畫面與少量捲回以解析狀態列與選單）。
const chatTerminalLines = 120;

/// 終端互動視窗歷史列數上限（L1：即時進入終端閱讀與互動）。
const interactiveTerminalLines = 1500;

/// 從頭接上時保留的完整終端歷史列數（L2／預設：對應網頁端 xterm.js 的 scrollback 5000）。
const defaultTerminalLines = 5000;

/// 影子終端一次解析多少位元組再讓出時間給畫面（8 MB 的回放分段解析約 0.5 秒：一段約 4 毫秒）。
const _shadowSlice = 64 * 1024;

/// 帶前綴（`<`、`=`、`>`）、結尾是 m 的 CSI：不是 SGR。
final _privateSgr = RegExp('\x1b\\[[<=>][0-9;:]*m');

/// 結尾還沒寫完的 CSI（只有 ESC，或 ESC [ 加參數還沒有結尾的字）。
final _openCsi = RegExp('\x1b(\\[[\x20-\x3f]*)?\$');

/// DEC 同步更新：Codex 先清除畫面，再分幾個訊框重畫，結束前保留上一張完整畫面。
final _syncMode = RegExp('\x1b\\[\\?([0-9;]+)([hl])');
const _syncTimeout = Duration(seconds: 1);
const _syncLimit = 1024 * 1024;

class SessionTerminal extends ChangeNotifier {
  SessionTerminal({this._cols = 120, this._rows = 40, this._maxLines = defaultTerminalLines}) {
    _start();
  }

  int _cols;
  int _rows;
  int _maxLines;
  late Terminal _terminal;
  late ByteConversionSink _input;

  /// 正在寫輸出（終端在這段期間送出的是對查詢的回答）；寫的是接上之後新來的輸出。
  var _writing = false;
  var _live = false;

  /// 終端回答查詢（只有新來的輸出觸發的；回放裡的不算）。
  void Function(String data)? onReply;

  /// 用終端的鍵盤編碼送出的輸入（實體鍵盤的方向鍵、滑鼠滾輪）。
  void Function(String data)? onInput;

  /// 上一段結尾還沒寫完的 CSI（留著跟下一段接起來）。
  var _carry = '';

  var _synchronized = false;
  final _pendingSync = <(String, bool)>[];
  var _syncLength = 0;
  Timer? _syncTimer;
  var _parsed = false;
  var _batchDepth = 0;
  var _batchDirty = false;

  @override
  void notifyListeners() {
    if (_disposed) return;
    if (_batchDepth > 0) {
      _batchDirty = true;
      return;
    }
    super.notifyListeners();
  }

  /// 合併同一批次內的多次寫入、改大小與模式套用通知（如接上時一次傾倒多筆攢著的回放訊框），結束時只觸發一次重繪。
  void batchWrite(void Function() fn) {
    _batchDepth++;
    try {
      fn();
    } finally {
      _batchDepth--;
      if (_batchDepth == 0) {
        final dirty = _batchDirty;
        _batchDirty = false;
        if (dirty && !_disposed) super.notifyListeners();
      }
    }
  }

  Terminal get terminal => _terminal;
  int get cols => _cols;
  int get rows => _rows;
  int get maxLines => _maxLines;
  int get bufferedLines => _terminal.buffer.lines.length;

  /// 影子終端待解析佇列中尚未消化的位元組總數。
  int get shadowQueuedBytes {
    var total = 0;
    for (final item in _shadowQueue) {
      if (item is Uint8List) total += item.length;
    }
    return total;
  }

  /// 游標畫不畫（xterm.js 的 isCursorInitialized）：終端拿到過焦點、送過按鍵（[showCursor]），或 CLI 切換過全螢幕畫面
  /// （DECSET／DECRST 47、1047、1049）之後才畫；在那之前沒有焦點也不畫空心的一格（網頁端看一般的 shell 時沒有游標）。
  /// 從頭重播、換上影子終端都不清掉（xterm.js 的 reset 不清）。
  bool get cursorShown => _cursorShown;
  var _cursorShown = false;

  /// 終端拿到焦點、送出按鍵時（xterm.js 的 _showCursor）：之後畫游標。
  void showCursor() {
    if (_cursorShown) return;
    _cursorShown = true;
    notifyListeners();
  }

  void _start() {
    _terminal = _TapTerminal(maxLines: math.max(_maxLines, _rows))..resize(_cols, _rows);
    (_terminal as _TapTerminal)._dynamicMaxLines = _maxLines;
    _bind();
  }

  /// 終端的回答與鍵盤編碼接到這一份；輸出照串流解碼（換上影子終端時重新接）。
  void _bind() {
    // 切換全螢幕畫面時開始畫游標（之後的 write 會通知）。
    (_terminal as _TapTerminal).onSwitch = () => _cursorShown = true;
    _terminal.onOutput = (data) {
      if (_writing) {
        if (_live) onReply?.call(data);
      } else {
        onInput?.call(data);
      }
    };
    // 輸出是 UTF-8 的位元組，一個字可能被切在兩框之間：照串流解碼，接得起來。
    _input = const Utf8Decoder(allowMalformed: true).startChunkedConversion(_Writer(this));
  }

  // ── 影子終端：在背景補齊完整的回放 ──

  SessionTerminal? _shadow;

  /// 影子終端排著的輸出（[Uint8List]）與改大小（[_ShadowSize]），照收到的順序解析。
  final _shadowQueue = ListQueue<Object>();
  var _shadowPumping = false;
  var _disposed = false;

  /// 補的這段期間這一份改過大小（這一條連線收到了新的 PTY 大小）：換上時照這一份的大小。
  var _resizedWhileShadowing = false;

  /// 影子終端排著的輸出都解析完時呼叫一次（[shadowSettled] 是 false 時等這個）。
  VoidCallback? onShadowSettled;

  /// 在背景補齊（另一條連線送來的完整回放或較大視窗）：之後 [writeShadow] 寫進另一份終端，這一份照舊（看得到的畫面、
  /// 讀選單的、新來的輸出都照常）；[commitShadow] 時一次換上。影子終端先照這一份的大小，那一條收到 PTY 的大小時照它改
  /// （[resizeShadow]）。
  void beginShadow({int? maxLines}) {
    cancelShadow();
    _shadow = SessionTerminal(cols: _cols, rows: _rows, maxLines: maxLines ?? _maxLines);
    _resizedWhileShadowing = false;
  }

  bool get shadowing => _shadow != null;

  /// 影子終端排著的都解析完了（可以 [commitShadow]）。
  bool get shadowSettled => _shadowQueue.isEmpty && !_shadowPumping;

  /// 寫進影子終端：排隊，每次只解析 [_shadowSlice]，段與段之間讓出時間給畫面（不卡住正在看的對話）。
  void writeShadow(Uint8List data) {
    if (_shadow == null || data.isEmpty) return;
    _shadowQueue.add(data);
    _pumpShadow();
  }

  /// 補齊那一條連線收到的 PTY 大小：排在已經寫進去的輸出後面改（前面的照原本的寬度解析、後面的照新的），都解析完了就馬上改。
  void resizeShadow(int cols, int rows) {
    final shadow = _shadow;
    if (shadow == null) return;
    if (shadowSettled) {
      shadow.resize(cols, rows);
      return;
    }
    _shadowQueue.add(_ShadowSize(cols, rows));
  }

  /// 補齊那一條連線收到的跳過區段 DEC 私有模式：排在輸出之前套用，確保後續訊框寫入正確緩衝區且不觸發查詢回覆。
  void applyShadowModes(String modes) {
    final shadow = _shadow;
    if (shadow == null || modes.isEmpty) return;
    if (shadowSettled) {
      shadow.applyModes(modes);
      return;
    }
    _shadowQueue.add(_ShadowModes(modes));
  }

  void _pumpShadow() {
    if (_shadowPumping) return;
    _shadowPumping = true;
    Timer.run(_shadowStep);
  }

  void _shadowStep() {
    final shadow = _shadow;
    if (_disposed || shadow == null) {
      _shadowPumping = false;
      _shadowQueue.clear();
      return;
    }
    var budget = _shadowSlice;
    while (budget > 0 && _shadowQueue.isNotEmpty) {
      final head = _shadowQueue.removeFirst();
      if (head is _ShadowSize) {
        shadow.resize(head.cols, head.rows);
      } else if (head is _ShadowModes) {
        shadow.applyModes(head.modes);
      } else if (head is Uint8List && head.length > budget) {
        shadow.write(Uint8List.sublistView(head, 0, budget));
        _shadowQueue.addFirst(Uint8List.sublistView(head, budget));
        budget = 0;
      } else if (head is Uint8List) {
        shadow.write(head);
        budget -= head.length;
      }
    }
    if (_shadowQueue.isNotEmpty) {
      Timer.run(_shadowStep);
      return;
    }
    _shadowPumping = false;
    final settled = onShadowSettled;
    onShadowSettled = null;
    settled?.call();
  }

  /// 換上影子終端（排著的要先解析完，見 [shadowSettled]）：只通知一次。
  void commitShadow() {
    final shadow = _shadow;
    if (shadow == null) return;
    assert(shadowSettled, '影子終端還有排著的輸出');
    _shadow = null;
    onShadowSettled = null;
    _input.close();
    shadow._input.close();
    // 若眼前的 PTY 已改大小，待更新的舊輸出仍須先照影子終端原本的欄數解析。
    if (_resizedWhileShadowing && (shadow._cols != _cols || shadow._rows != _rows)) shadow._flushSync();
    _maxLines = shadow._maxLines;
    _terminal = shadow._terminal;
    _carry = shadow._carry;
    _clearSync();
    _synchronized = shadow._synchronized;
    _pendingSync.addAll(shadow._pendingSync);
    _syncLength = shadow._syncLength;
    shadow._clearSync();
    if (_synchronized) _armSync();
    _cursorShown = _cursorShown || shadow._cursorShown;
    if (_resizedWhileShadowing) {
      // 補的這段期間這一條連線收到了新的 PTY 大小：照它（那一條還沒收到的話；收到過的同一個大小不必再改）。
      if (shadow._cols != _cols || shadow._rows != _rows) _terminal.resize(_cols, _rows);
    } else {
      // 照那一條收到的 PTY 大小（這一份還沒收到大小時是預設的 120×40）。
      _cols = shadow._cols;
      _rows = shadow._rows;
    }
    _resizedWhileShadowing = false;
    _bind();
    notifyListeners();
  }

  /// 不補了（連線斷了、不看這個會話了、從頭重新接上）。
  void cancelShadow() {
    _shadow?.dispose();
    _shadow = null;
    _shadowQueue.clear();
    onShadowSettled = null;
    _resizedWhileShadowing = false;
  }

  @override
  void dispose() {
    _disposed = true;
    _clearSync();
    cancelShadow();
    _input.close();
    super.dispose();
  }

  /// 套用後端在 `tail` 跳過區段掃描出的關鍵 DEC 私有模式還原序列（以回放模式寫入，不向 PTY 送出查詢回覆）。
  void applyModes(String modes) {
    if (modes.isEmpty) return;
    _parsed = false;
    final prevWriting = _writing;
    final prevLive = _live;
    _writing = true;
    _live = false;
    try {
      _parse(modes);
    } finally {
      _writing = prevWriting;
      _live = prevLive;
    }
    if (_parsed) notifyListeners();
  }

  /// 動態調整終端緩衝區保留的最大列數；縮小時裁去最舊的捲回歷史並保留底部可視畫面與游標位置。
  void setMaxLines(int next) {
    if (next == _maxLines || next < 40) return;
    _maxLines = next;
    final trimmed = (_terminal as _TapTerminal).setMaxLines(next);
    if (trimmed) notifyListeners();
  }

  /// 從頭重播之前（重新接上、後端要求重新同步）：清掉舊的畫面。
  void reset() {
    _input.close();
    _carry = '';
    _clearSync();
    _start();
    notifyListeners();
  }

  /// 寫進一段輸出；[live] 是接上之後新來的（不是回放）。
  void write(Uint8List data, {bool live = false}) {
    _parsed = false;
    _writing = true;
    _live = live;
    try {
      _input.add(data);
    } finally {
      _writing = false;
      _live = false;
    }
    if (_parsed) notifyListeners();
  }

  void _parse(String text) {
    var data = '$_carry$text';
    _carry = '';
    final open = _openCsi.firstMatch(data);
    if (open != null) {
      _carry = data.substring(open.start);
      data = data.substring(0, open.start);
    }
    if (data.contains('\x1b[')) data = data.replaceAll(_privateSgr, '');
    if (data.isEmpty) return;
    var start = 0;
    for (final match in _syncMode.allMatches(data)) {
      if (!match.group(1)!.split(';').contains('2026')) continue;
      _accept(data.substring(start, match.start));
      if (match.group(2) == 'h') {
        if (!_synchronized) {
          _synchronized = true;
          _armSync();
        }
        _accept(match.group(0)!);
      } else {
        _accept(match.group(0)!);
        _flushSync();
      }
      start = match.end;
    }
    _accept(data.substring(start));
  }

  void _accept(String data) {
    if (data.isEmpty) return;
    if (!_synchronized) return _parseNow(data);
    _pendingSync.add((data, _live));
    _syncLength += data.length;
    // 異常程式沒有送結束標記時，不能無限累積輸出或永遠停住畫面。
    if (_syncLength >= _syncLimit) _flushSync();
  }

  void _armSync() {
    _syncTimer = Timer(_syncTimeout, () {
      if (_disposed) return;
      _parsed = false;
      _flushSync();
      if (_parsed) notifyListeners();
    });
  }

  void _clearSync() {
    _syncTimer?.cancel();
    _syncTimer = null;
    _synchronized = false;
    _pendingSync.clear();
    _syncLength = 0;
  }

  void _flushSync() {
    _syncTimer?.cancel();
    _syncTimer = null;
    _synchronized = false;
    final writing = _writing;
    final live = _live;
    _writing = true;
    try {
      for (final (data, wasLive) in _pendingSync) {
        // 同步更新可能從回放跨到即時輸出；查詢只替原本的即時訊框回覆。
        _live = wasLive;
        _parseNow(data);
      }
    } finally {
      _pendingSync.clear();
      _syncLength = 0;
      _writing = writing;
      _live = live;
    }
  }

  void _parseNow(String data) {
    _parsed = true;
    try {
      _terminal.write(data);
    } catch (_) {
      // 不完整的序列讓解析器丟出例外：還沒解析的留在它的佇列裡，接著解析（最多幾次，免得一直丟）。
      for (var attempt = 0; attempt < 8; attempt++) {
        try {
          _terminal.write('');
          return;
        } catch (_) {}
      }
    }
  }

  /// PTY 的大小（後端的 size 訊息）：照它排，讀到的畫面才跟 CLI 畫的一樣。影子終端不跟著改（照補齊那一條收到的，見
  /// [resizeShadow]），換上時才照這一份的大小。
  void resize(int cols, int rows) {
    if (cols == _cols && rows == _rows) return;
    // 改大小訊息排在前一段輸出之後；待更新的內容仍須照當時的欄列數解析。
    _flushSync();
    _cols = cols;
    _rows = rows;
    _terminal.resize(cols, rows);
    if (_shadow != null) _resizedWhileShadowing = true;
    notifyListeners();
  }

  /// 這一刻看得到的那幾列（網頁端 Terminal.tsx 的 screen()：`translateToString(true)`，去掉行尾空白）。
  List<String> screen() {
    final buffer = _terminal.buffer;
    final top = buffer.height - _terminal.viewHeight;
    return [
      for (var row = 0; row < _terminal.viewHeight; row++)
        top + row >= 0 && top + row < buffer.height ? lineText(buffer.lines[top + row]) : '',
    ];
  }

  /// 讀選單用的畫面：終端自動折行的列接回一行（網頁端 Terminal.tsx 的 lines()）。不先去掉每列尾端的空白：
  /// 在空白處折行時，接回去才不會把字黏在一起。
  List<String> lines() {
    final buffer = _terminal.buffer;
    final top = buffer.height - _terminal.viewHeight;
    final out = <String>[];
    for (var row = 0; row < _terminal.viewHeight; row++) {
      final index = top + row;
      if (index < 0 || index >= buffer.height) {
        out.add('');
        continue;
      }
      final line = buffer.lines[index];
      final text = lineText(line, trim: false);
      if (line.isWrapped && out.isNotEmpty) {
        out[out.length - 1] += text;
      } else {
        out.add(text);
      }
    }
    return [for (final line in out) line.trimRight()];
  }

  /// 整個終端的文字（「复制终端输出」，網頁端 Terminal.tsx 的 text()）：保留的歷史加上畫面，自動折行的接回一行，
  /// 最後的空行去掉。
  String text() {
    final buffer = _terminal.buffer;
    final out = <String>[];
    for (var index = 0; index < buffer.height; index++) {
      final line = buffer.lines[index];
      final text = lineText(line);
      if (line.isWrapped && out.isNotEmpty) {
        out[out.length - 1] += text;
      } else {
        out.add(text);
      }
    }
    while (out.isNotEmpty && out.last.trim().isEmpty) {
      out.removeLast();
    }
    return out.join('\n');
  }

  /// 是不是在全螢幕畫面（alt screen，Claude Code 的 /tui fullscreen）。
  bool get fullscreen => _terminal.isUsingAltBuffer;

  /// 方向鍵用應用程式的游標模式（DECCKM：`ESC O A` 而不是 `ESC [ A`）。
  bool get applicationCursor => _terminal.cursorKeysMode;

  /// CLI 開了焦點回報（DECSET 1004）。
  bool get focusReporting => _terminal.reportFocusMode;
}

/// 一列的文字，照 xterm.js 的 `translateToString(true)`：沒寫過的格子是空白（`xterm` 套件的 getText 會略過，
/// 用游標移動留下的空白就不見了，字黏在一起），寬字元（中文）的後半格略過，行尾的空白去掉。
String lineText(BufferLine line, {bool trim = true}) {
  final out = StringBuffer();
  var wide = false;
  for (var index = 0; index < line.length; index++) {
    final code = line.getCodePoint(index);
    // 寬字元之後那一格記成 0，跟沒寫過的格子一樣：照前一格是不是寬字元分。
    if (wide) {
      wide = false;
      if (code == 0) continue;
    }
    out.writeCharCode(code == 0 ? 0x20 : code);
    wide = line.getWidth(index) == 2;
  }
  final text = out.toString();
  return trim ? text.trimRight() : text;
}

/// 補上 xterm 套件跟 xterm.js 不一樣的地方（見檔案開頭）。
class _TapTerminal extends Terminal {
  // 套件自己的重排關掉：主畫面改由 [resize] 照 xterm.js 排。
  _TapTerminal({required super.maxLines}) : _dynamicMaxLines = maxLines, super(reflowEnabled: false);

  int _dynamicMaxLines;

  @override
  int get maxLines => _dynamicMaxLines;

  /// 更新環形緩衝區上限；若現有主緩衝列數超過新上限，裁去最舊的捲回列並完整保留底部可視區域與游標相對位置。
  bool setMaxLines(int next) {
    _dynamicMaxLines = next;
    final capacity = math.max(next, viewHeight);
    final main = mainBuffer;
    var trimmed = false;
    if (main.lines.length > capacity) {
      final all = main.lines.toList();
      final kept = all.sublist(all.length - capacity);
      main.lines.clear();
      main.lines.maxLength = capacity;
      main.lines.replaceWith(kept);
      main.setCursorY(main.cursorY.clamp(0, viewHeight - 1));
      trimmed = true;
    } else if (main.lines.maxLength != capacity) {
      main.lines.maxLength = capacity;
    }
    final alt = altBuffer;
    if (alt.lines.length <= capacity && alt.lines.maxLength != capacity) {
      alt.lines.maxLength = capacity;
    }
    return trimmed;
  }

  /// CLI 切換了全螢幕畫面（DECSET／DECRST 47、1047、1049）：xterm.js 從這時起畫游標。
  VoidCallback? onSwitch;

  @override
  void useAltBuffer() {
    super.useAltBuffer();
    onSwitch?.call();
  }

  @override
  void useMainBuffer() {
    super.useMainBuffer();
    onSwitch?.call();
  }

  /// 換掉主畫面的每一列。套件的 `replaceWith` 照舊的起點放進新的列、最後才把起點歸零：捲回塞滿（超過 [maxLines] 列，
  /// 環形緩衝繞過圈、起點不在 0）時讀到空的格子，之後每次排版、改大小都丟例外導致終端整個空白。
  /// 先 `clear()` 把起點歸零再換（列的編號照 `_absoluteStartIndex` 算，照舊一致）。
  static void _replaceLines(Buffer buffer, List<BufferLine> lines) {
    buffer.lines
      ..clear()
      ..replaceWith(lines);
  }

  /// 套件在捲動區域內搬列時，以索引指定同一個列物件，後續覆寫來源格會把已搬走的列標成脫離緩衝。
  /// Codex 非全螢幕模式保留底部輸入區，下一次在它前面插入歷史列就因此丟出例外；只重新附著可視區域的列。
  void _attachMovedRows() {
    final lines = buffer.lines;
    for (var i = buffer.scrollBack; i < lines.length; i++) {
      final line = lines[i];
      if (!line.attached) lines[i] = line;
    }
  }

  bool get _movesRowsAtBottom => (isUsingAltBuffer || buffer.marginTop > 0) && buffer.cursorY == buffer.marginBottom;

  // ── 跳格：套件不認 CBT（`CSI Ps Z`，往回跳 Ps 個跳格點）與 CHT（`CSI Ps I`，往前跳），照 xterm 補上。套件的跳格點是私有的、
  // 而且設定跳格點（HTS，`ESC H`）沒有真的設上，這裡另記一份，Tab（`\t`）也照這一份跳：跳格點的位置跟 xterm 一致；Tab 到行尾
  // 沒有跳格點時照套件停在行尾等換行（xterm 停在最後一欄）。 ──

  /// 每一欄是不是跳格點：預設每 8 欄一個。
  final _tabStops = List<bool>.generate(_tabColumns, (column) => column % 8 == 0);
  static const _tabColumns = 1024;
  static final _tabCsi = RegExp('\x1b\\[(\\d*)([IZ])');

  @override
  void write(String data) {
    if (!data.contains('\x1b[')) return super.write(data);
    var start = 0;
    for (final match in _tabCsi.allMatches(data)) {
      if (match.start > start) super.write(data.substring(start, match.start));
      final count = math.max(1, int.tryParse(match.group(1)!) ?? 1);
      match.group(2) == 'Z' ? _tabBackward(count) : _tabForward(count);
      start = match.end;
    }
    if (start == 0) return super.write(data);
    if (start < data.length) super.write(data.substring(start));
    notifyListeners();
  }

  bool _isStop(int column) => column >= 0 && column < _tabColumns && _tabStops[column];

  /// CHT：往前跳 [count] 個跳格點，到底停在最後一欄（xterm 的 nextStop）。
  void _tabForward(int count) {
    final cols = viewWidth;
    var x = buffer.cursorX;
    for (var i = 0; i < count && x < cols - 1; i++) {
      do {
        x++;
      } while (x < cols && !_isStop(x));
    }
    buffer.setCursorX(math.min(x, cols - 1));
  }

  /// CBT：往回跳 [count] 個跳格點，到頭停在第 0 欄（xterm 的 prevStop）。
  void _tabBackward(int count) {
    var x = buffer.cursorX;
    for (var i = 0; i < count && x > 0; i++) {
      do {
        x--;
      } while (x > 0 && !_isStop(x));
    }
    buffer.setCursorX(math.max(x, 0));
  }

  @override
  void tab() {
    final cols = viewWidth;
    var next = buffer.cursorX + 1;
    while (next < cols && !_isStop(next)) {
      next++;
    }
    if (next < cols) {
      buffer.setCursorX(next);
    } else {
      // 跟套件一樣：沒有下一個跳格點時停在行尾、等下一個字換行。
      buffer.setCursorX(cols);
      buffer.cursorGoForward();
    }
  }

  @override
  void setTapStop() {
    super.setTapStop();
    final x = buffer.cursorX;
    if (x < _tabColumns) _tabStops[x] = true;
  }

  @override
  void clearTabStopUnderCursor() {
    super.clearTabStopUnderCursor();
    final x = buffer.cursorX;
    if (x < _tabColumns) _tabStops[x] = false;
  }

  @override
  void clearAllTabStops() {
    super.clearAllTabStops();
    _tabStops.fillRange(0, _tabColumns, false);
  }

  @override
  void scrollUp(int amount) {
    super.scrollUp(amount);
    _attachMovedRows();
  }

  @override
  void scrollDown(int amount) {
    super.scrollDown(amount);
    _attachMovedRows();
  }

  @override
  void deleteLines(int amount) {
    super.deleteLines(amount);
    _attachMovedRows();
  }

  @override
  void lineFeed() {
    final movesRows = _movesRowsAtBottom;
    super.lineFeed();
    if (movesRows) _attachMovedRows();
  }

  @override
  void index() {
    final movesRows = _movesRowsAtBottom;
    super.index();
    if (movesRows) _attachMovedRows();
  }

  @override
  void nextLine() {
    final movesRows = _movesRowsAtBottom;
    super.nextLine();
    if (movesRows) _attachMovedRows();
  }

  @override
  void reverseIndex() {
    final movesRows = buffer.cursorY == buffer.marginTop;
    super.reverseIndex();
    if (movesRows) _attachMovedRows();
  }

  @override
  void repeatPreviousCharacter(int count) {
    super.repeatPreviousCharacter(count);
    if (isUsingAltBuffer || buffer.marginTop > 0) _attachMovedRows();
  }

  static bool _hasAltContent(BufferLine line, int cols) {
    final count = math.min(line.length, cols);
    for (var col = 0; col < count; col++) {
      final code = line.getCodePoint(col);
      if (code != 0 && code != 0x20) return true;
      if (line.getBackground(col) != 0) return true;
    }
    return false;
  }

  /// 改大小：主畫面照 xterm.js 重排（state/terminal_reflow.dart）。套件改大小時先給它一份空的主畫面（它照舊改欄列數、
  /// 全螢幕畫面那一份），改完換上照 xterm.js 排好的列與游標。
  @override
  void resize(int newWidth, int newHeight, [int? pixelWidth, int? pixelHeight]) {
    final cols = viewWidth;
    final rows = viewHeight;
    final width = math.max(newWidth, 1);
    final height = math.max(newHeight, 1);
    if (width == cols && height == rows) {
      super.resize(newWidth, newHeight, pixelWidth, pixelHeight);
      return;
    }
    final main = mainBuffer;
    final lines = main.lines.toList();
    final x = main.cursorX;
    final y = main.cursorY;
    final alt = altBuffer;
    // 全螢幕僅高度縮小（如手機喚醒鍵盤）時，暫時保留至有效末列的最後 height 列，
    // 避免 PTY 回報新高度至 CLI 完成重繪之間先露出頂部第一行再跳回底部。
    final altLines = isUsingAltBuffer && width == cols && height < rows ? alt.lines.toList() : null;
    final altX = alt.cursorX;
    final altY = alt.cursorY;
    final capacity = math.max(_dynamicMaxLines, height);
    if (main.lines.maxLength < capacity) main.lines.maxLength = capacity;
    if (alt.lines.maxLength < capacity) alt.lines.maxLength = capacity;
    _replaceLines(main, [for (var row = 0; row < rows; row++) BufferLine(cols)]);
    super.resize(newWidth, newHeight, pixelWidth, pixelHeight);
    if (altLines != null && altLines.length >= rows) {
      var last = altY.clamp(0, altLines.length - 1);
      for (var index = altLines.length - 1; index > last; index--) {
        if (_hasAltContent(altLines[index], cols)) {
          last = index;
          break;
        }
      }
      if (last >= height) {
        final start = last + 1 - height;
        _replaceLines(alt, altLines.sublist(start, start + height));
        alt.setCursorX(altX.clamp(0, width - 1));
        alt.setCursorY((altY - start).clamp(0, height - 1));
      }
    }
    final result = reflowResize(
      lines,
      x: x,
      y: y,
      cols: cols,
      rows: rows,
      newCols: width,
      newRows: height,
      maxLength: capacity,
    );
    _replaceLines(main, result.lines);
    main.setCursorX(result.x);
    main.setCursorY(result.y);
  }

  /// 量字寬用的一格（套件的 wcwidth 沒有匯出，寫進一格再讀回它記的寬）。
  final _probe = BufferLine(1);

  /// 游標位置的回答（`ESC[6n`）：套件從 0 起算，xterm.js 與規範是從 1 起算（Codex 照它擺畫面，差一就錯一列）。
  @override
  void sendCursorPosition() => onOutput?.call('\x1b[${buffer.cursorY + 1};${buffer.cursorX + 1}R');

  /// 第二裝置屬性（`ESC[>c`）：照 xterm.js 的回答。
  @override
  void sendSecondaryDeviceAttributes() => onOutput?.call('\x1b[>0;276;0c');

  /// 第三裝置屬性（`ESC[=c`）、視窗大小（`ESC[18t`）：xterm.js 預設不回答，這裡也不回答。
  @override
  void sendTertiaryDeviceAttributes() {}

  @override
  void sendSize() {}

  @override
  void writeChar(int char) {
    final mayScroll = _movesRowsAtBottom && buffer.cursorX >= viewWidth - 2;
    _writePrintable(char);
    if (mayScroll) _attachMovedRows();
  }

  void _writePrintable(int char) {
    if (char < 0x20 || char == 0x7f || (char >= 0x80 && char < 0xa0)) return;
    if (char < 0x300) return super.writeChar(char);
    _probe.setCodePoint(0, char);
    final width = _probe.getWidth(0);
    if (width == 0) return;
    // 套件的 cursorX 在「剛寫滿最後一欄、等著換列」時也是最後一欄，分不出來：寫完再看寬字元是不是落在最後一欄。
    if (width != 2 || !autoWrapMode || viewWidth < 2 || buffer.cursorX != viewWidth - 1) {
      return super.writeChar(char);
    }
    final line = buffer.lines[buffer.absoluteCursorY];
    super.writeChar(char);
    if (line.getCodePoint(viewWidth - 1) != char || line.getWidth(viewWidth - 1) != 2) return;
    // 落在最後一欄（下一列開頭多了一格空的、游標在第二格）：最後一欄留空，寬字元搬到下一列開頭。
    final next = buffer.lines[buffer.absoluteCursorY];
    line.setCell(viewWidth - 1, 0, 1, cursor);
    next.setCell(0, char, 2, cursor);
    next.setCell(1, 0, 0, cursor);
    setCursorX(2);
  }
}

/// 影子終端排著的一次改大小（[SessionTerminal.resizeShadow]）。
class _ShadowSize {
  const _ShadowSize(this.cols, this.rows);

  final int cols;
  final int rows;
}

/// 影子終端排著的一次 DEC 私有模式還原（[SessionTerminal.applyShadowModes]）。
class _ShadowModes {
  const _ShadowModes(this.modes);

  final String modes;
}

class _Writer implements Sink<String> {
  _Writer(this.owner);

  final SessionTerminal owner;

  @override
  void add(String data) => owner._parse(data);

  @override
  void close() {}
}
