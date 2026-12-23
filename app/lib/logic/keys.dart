// 鍵帽列：手機缺少的實體按鍵。只產生使用者按下的終端位元組，不代替使用者輸入任何內容。逐行照 web/src/keys.ts；
// 測試在 test/logic/keys_test.dart（搬自 web/src/keys.test.ts）。
//
// 跟網頁端的對照：鍵的名稱是 enum（網頁端是字串）；`applyModifiers` 照碼點算長度（網頁端 `[...text]`）。

enum KeyId { esc, backtab, interrupt, slash, up, pageup, pagedown, tab, ctrl, alt, left, down, right, enter }

/// 黏滯的 Ctrl、Alt：只作用於下一個鍵。
typedef Modifiers = ({bool ctrl, bool alt});

const noModifiers = (ctrl: false, alt: false);

const keyRows = [
  [KeyId.esc, KeyId.backtab, KeyId.interrupt, KeyId.slash, KeyId.up, KeyId.pageup, KeyId.pagedown],
  [KeyId.tab, KeyId.ctrl, KeyId.alt, KeyId.left, KeyId.down, KeyId.right, KeyId.enter],
];

/// 鍵的名稱（無障礙）。
const keyNames = {
  KeyId.esc: 'Esc',
  KeyId.backtab: 'Shift+Tab',
  KeyId.interrupt: 'Ctrl+C',
  KeyId.slash: '斜杠',
  KeyId.up: '上方向键',
  KeyId.pageup: 'Page Up',
  KeyId.pagedown: 'Page Down',
  KeyId.tab: 'Tab',
  KeyId.ctrl: 'Ctrl 修饰键',
  KeyId.alt: 'Alt 修饰键',
  KeyId.left: '左方向键',
  KeyId.down: '下方向键',
  KeyId.right: '右方向键',
  KeyId.enter: '回车',
};

/// 長按會連發的鍵。
const repeating = {KeyId.up, KeyId.down, KeyId.left, KeyId.right};

/// 只是在 CLI 的選單裡移動、還沒回應的按鍵（網頁端 SessionView 的 MOVE_KEYS）：「在等你」與鍵帽都留著。
const moveKeys = {
  KeyId.up,
  KeyId.down,
  KeyId.left,
  KeyId.right,
  KeyId.tab,
  KeyId.backtab,
  KeyId.pageup,
  KeyId.pagedown,
};

const _arrows = {KeyId.up: 'A', KeyId.down: 'B', KeyId.right: 'C', KeyId.left: 'D'};

/// xterm 的修飾參數：1 + Shift(1) + Alt(2) + Ctrl(4)。
int _parameter(Modifiers modifiers) => 1 + (modifiers.alt ? 2 : 0) + (modifiers.ctrl ? 4 : 0);

String encodeKey(KeyId id, [Modifiers modifiers = noModifiers, bool applicationCursor = false]) {
  final arrow = _arrows[id];
  if (arrow != null) {
    final value = _parameter(modifiers);
    if (value > 1) return '\x1b[1;$value$arrow';
    return applicationCursor ? '\x1bO$arrow' : '\x1b[$arrow';
  }
  final meta = modifiers.alt ? '\x1b' : '';
  switch (id) {
    case KeyId.esc:
      return '\x1b';
    case KeyId.backtab:
      return '\x1b[Z';
    case KeyId.interrupt:
      return '\x03';
    case KeyId.tab:
      return '$meta\t';
    case KeyId.enter:
      // Alt+Enter 是 Claude Code 等 CLI 的原生換行鍵。
      return '$meta\r';
    case KeyId.slash:
      return applyModifiers('/', modifiers);
    case KeyId.pageup:
    case KeyId.pagedown:
      final code = id == KeyId.pageup ? 5 : 6;
      final value = _parameter(modifiers);
      return value > 1 ? '\x1b[$code;$value~' : '\x1b[$code~';
    default:
      return '';
  }
}

/// 黏滯 Ctrl/Alt 套用到下一個輸入字元（軟鍵盤或鍵帽），規則與 xterm 相同。
String applyModifiers(String text, Modifiers modifiers) {
  if (!modifiers.ctrl && !modifiers.alt) return text;
  final characters = text.runes.toList();
  if (characters.length != 1) return text;
  var value = String.fromCharCode(characters.first);
  if (modifiers.ctrl) {
    final lower = value.toLowerCase();
    final code = lower.codeUnitAt(0);
    if (lower.length == 1 && code >= 0x61 && code <= 0x7a) {
      value = String.fromCharCode(code - 96);
    } else if (value == ' ' || value == '@' || value == '2') {
      value = '\x00';
    } else if (value == '[' || value == '3') {
      value = '\x1b';
    } else if (value == r'\' || value == '4') {
      value = '\x1c';
    } else if (value == ']' || value == '5') {
      value = '\x1d';
    } else if (value == '^' || value == '6') {
      value = '\x1e';
    } else if (value == '_' || value == '-' || value == '7' || value == '/') {
      value = '\x1f';
    } else if (value == '?' || value == '8') {
      value = '\x7f';
    }
  }
  return modifiers.alt ? '\x1b$value' : value;
}

/// 貼進終端的位元組（xterm.js 的 prepareTextForTerminal 與 bracketTextForPaste）：換行一律換成回車；CLI 開了括號粘貼
/// （`ESC [ ? 2004 h`）時前後包上 `ESC [ 200 ~`、`ESC [ 201 ~`，字裡原本的這兩個標記拿掉，貼上的字不會提早結束粘貼。
String pasteData(String text, {required bool bracketed}) {
  final body = text.replaceAll('\x1b[200~', '').replaceAll('\x1b[201~', '').replaceAll(RegExp(r'\r?\n'), '\r');
  return bracketed ? '\x1b[200~$body\x1b[201~' : body;
}

/// 輸入框這一次插入的字（網頁端 beforeinput 的 `event.data`）：Flutter 只拿得到改之前、改之後的字，比對頭尾相同的部分，
/// 中間換上的就是插入的。只刪不插（退格、剪下）時是空的。
String insertedText(String before, String after) {
  final most = before.length < after.length ? before.length : after.length;
  var head = 0;
  while (head < most && before.codeUnitAt(head) == after.codeUnitAt(head)) {
    head++;
  }
  var tail = 0;
  while (tail < most - head &&
      before.codeUnitAt(before.length - 1 - tail) == after.codeUnitAt(after.length - 1 - tail)) {
    tail++;
  }
  // 不從代理對的中間切開（表情這類一個字兩個碼元的）。
  if (head > 0 && head < after.length && _low(after.codeUnitAt(head))) head--;
  final end = after.length - tail;
  return head >= end ? '' : after.substring(head, end < after.length && _low(after.codeUnitAt(end)) ? end + 1 : end);
}

bool _low(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

/// 一段字的最後一個字（照碼點，網頁端 `data.slice(-1)` 在表情上會切到半個，這裡取整個）。
String lastCharacter(String text) => text.isEmpty ? '' : String.fromCharCode(text.runes.last);
