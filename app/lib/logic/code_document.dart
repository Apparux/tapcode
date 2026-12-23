// 程式碼編輯器（ui/code_editor.dart）的文件與編輯規則，對應網頁端 web/src/FileEditor.tsx 用的 CodeMirror 6（basicSetup）：
// - 文件：整份字串加上每一行開頭的位置（改一段時只重算改到的那幾行，後面的照差值平移）。
// - 復原：打字、刪字（CodeMirror 的 input.type、delete）在上一次改動的 500ms 內、位置接在一起時併進上一步（newGroupDelay），
//   換行、縮排、貼上、取代自己一步（之後接著打的字照樣併進它，跟 CodeMirror 一樣）；拼音組字的每一次更新也併進同一步。
//   一步裡記著每一次的改動，復原時倒著還原。
// - 編輯規則（@codemirror/commands、autocomplete、lang-markdown）：換行照上一行縮排、在 `{}` 中間換行拆成三行
//   （insertNewlineAndIndent）、Markdown 的清單與引用接著寫（insertNewlineContinueMarkup）、Tab 整行縮排一層（indentMore，
//   兩個空格）、Shift+Tab 退一層、行首空白裡的退格退到上一層（deleteCharBackward）、括號與引號自動補上另一半、在自動補上
//   的另一半前面打同一個字時跳過去、在一對括號中間退格兩個一起刪（closeBrackets）、游標旁的括號找配對的那一個
//   （bracketMatching，最多找 10000 字）。
import 'dart:math' as math;

import 'package:flutter/services.dart' show TextRange, TextSelection;

/// 縮排一層（CodeMirror 的 indentUnit 預設兩個空格）。
const indentUnit = '  ';

/// 一份文件：整份字串與每一行開頭的位置。行以 `\n` 分開（`\r\n` 由讀進來的那一層換掉，存回去時換回來）。
class CodeText {
  CodeText(String text) : _text = text, _starts = _lineStartsOf(text, 0, 0);

  String _text;
  List<int> _starts;

  String get text => _text;
  int get length => _text.length;
  int get lineCount => _starts.length;

  /// 第 [line] 行（從 0 起）開頭的位置。
  int lineStart(int line) => _starts[line];

  /// 第 [line] 行結尾的位置（不含換行）。
  int lineEnd(int line) => line + 1 < _starts.length ? _starts[line + 1] - 1 : _text.length;

  String lineText(int line) => _text.substring(lineStart(line), lineEnd(line));

  /// [offset] 在第幾行（二分搜尋）。
  int lineOf(int offset) {
    var low = 0;
    var high = _starts.length - 1;
    while (low < high) {
      final middle = (low + high + 1) >> 1;
      if (_starts[middle] <= offset) {
        low = middle;
      } else {
        high = middle - 1;
      }
    }
    return low;
  }

  /// 把 [start]–[end] 換成 [insert]：只重算改到的那幾行，後面的行照差值平移。
  void replace(int start, int end, String insert) {
    final first = lineOf(start);
    final last = lineOf(end);
    _text = _text.replaceRange(start, end, insert);
    final delta = insert.length - (end - start);
    final added = _lineStartsOf(insert, start, 1);
    final tail = [for (var line = last + 1; line < _starts.length; line++) _starts[line] + delta];
    _starts = [..._starts.sublist(0, first + 1), ...added, ...tail];
  }

  /// [text] 裡每個換行後面那一行的開頭（加上 [base]）；[skip] 為 0 時第一行（位置 [base]）也算。
  static List<int> _lineStartsOf(String text, int base, int skip) {
    final starts = <int>[if (skip == 0) base];
    var at = text.indexOf('\n');
    while (at >= 0) {
      starts.add(base + at + 1);
      at = text.indexOf('\n', at + 1);
    }
    return starts;
  }
}

/// 一次改動：把 [start] 起的 [removed] 換成 [inserted]，前後的選取。
class CodeChange {
  const CodeChange({
    required this.start,
    required this.removed,
    required this.inserted,
    required this.before,
    required this.after,
  });

  final int start;
  final String removed;
  final String inserted;
  final TextSelection before;
  final TextSelection after;
}

/// 復原的一步：一次或幾次接在一起的改動。
class _Step {
  _Step(this.kind, this.at, this.change) : changes = [change];

  final String? kind;
  int at;
  CodeChange change;
  final List<CodeChange> changes;
}

/// 復原與重做（CodeMirror 的 history：連續打字併成一步）。
class CodeHistory {
  final _undo = <_Step>[];
  final _redo = <_Step>[];

  /// 這段時間內、接在上一次後面的改動併進同一步（CodeMirror 的 newGroupDelay）。
  static const joinWithin = Duration(milliseconds: 500);

  /// 最多記幾步（CodeMirror 的 minDepth 是 100，這裡多留一些）。
  static const depth = 300;

  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;

  void clear() {
    _undo.clear();
    _redo.clear();
  }

  /// 能併進上一步的改動（CodeMirror 的 joinableUserEvent：input.type、delete）。
  static const joinable = {'input', 'delete'};

  /// 記下一次改動。[kind] 是打字、刪字（[joinable]）、[at] 在上一次的 [joinWithin] 內、位置接在一起時併進上一步。
  void record(CodeChange change, {String? kind, required DateTime at}) {
    _redo.clear();
    final last = _undo.lastOrNull;
    if (last != null &&
        joinable.contains(kind) &&
        at.difference(DateTime.fromMillisecondsSinceEpoch(last.at)) < joinWithin &&
        _touches(last.change, change)) {
      last
        ..changes.add(change)
        ..change = change
        ..at = at.millisecondsSinceEpoch;
      return;
    }
    _undo.add(_Step(kind, at.millisecondsSinceEpoch, change));
    if (_undo.length > depth) _undo.removeAt(0);
  }

  /// 新的改動接在上一次改動的範圍上（打字接在後面、退格接在前面、組字換掉同一段）。
  static bool _touches(CodeChange previous, CodeChange next) {
    final end = previous.start + previous.inserted.length;
    return next.start >= previous.start - next.removed.length && next.start <= end;
  }

  /// 拿出要復原的一步（倒著還原的改動），放到重做那一邊。
  List<CodeChange>? undo() {
    final step = _undo.isEmpty ? null : _undo.removeLast();
    if (step == null) return null;
    _redo.add(step);
    return step.changes;
  }

  /// 拿出要重做的一步（照順序再做一次的改動），放回復原那一邊。
  List<CodeChange>? redo() {
    final step = _redo.isEmpty ? null : _redo.removeLast();
    if (step == null) return null;
    _undo.add(step);
    return step.changes;
  }

  /// 之後的改動不再併進最後一步（游標移走、存檔之後）。
  void seal() {
    final last = _undo.lastOrNull;
    if (last != null) last.at = 0;
  }
}

/// 一段改動：把 [start]–[end] 換成 [insert]，之後選取 [selection]。
typedef CodeEdit = ({int start, int end, String insert, TextSelection selection});

bool _space(int unit) => unit == 0x20 || unit == 0x09;

/// 一行開頭的空白。
String leadingSpace(String line) {
  var end = 0;
  while (end < line.length && _space(line.codeUnitAt(end))) {
    end++;
  }
  return line.substring(0, end);
}

const _opening = {'(': ')', '[': ']', '{': '}'};
const _closing = {')': '(', ']': '[', '}': '{'};

/// 以括號分層的語言（換行時在左括號後面多縮一層）；Markdown、YAML 等照各自的規則。
bool _bracketed(String? language) => !const {'markdown', 'yaml', 'ini', 'bash', 'shell', null}.contains(language);

/// Markdown 的清單、引用、編號清單的開頭（lang-markdown 的 insertNewlineContinueMarkup）。
final _markup = RegExp(r'^(\s*)(?:([-*+])(\s+)(\[[ xX]\]\s+)?|(\d+)([.)])(\s+)|(>\s?))');

/// 在 [offset]（游標，沒有選取）按換行：照上一行的縮排換行（CodeMirror 的 insertNewlineAndIndent）。在 `{}`、`[]`、`()`
/// 中間時拆成三行、中間那一行多縮一層；左括號後面換行多縮一層；YAML 冒號結尾、Python 冒號結尾多縮一層；游標後面的空白
/// 拿掉；Markdown 的清單與引用接著寫，空的那一項按換行結束清單。
CodeEdit newlineAt(CodeText doc, int offset, {String? language}) {
  final line = doc.lineOf(offset);
  final start = doc.lineStart(line);
  final lineText = doc.lineText(line);
  final column = offset - start;
  final before = lineText.substring(0, column);
  var end = offset;
  while (end < doc.lineEnd(line) && _space(doc.text.codeUnitAt(end))) {
    end++;
  }
  var indent = leadingSpace(before);
  if (language == 'markdown') {
    final match = _markup.firstMatch(lineText);
    if (match != null && column >= match.end) {
      // 空的一項：拿掉這一項的記號，結束清單（不換行）。
      if (lineText.substring(match.end).trim().isEmpty && end == doc.lineEnd(line)) {
        final keep = match.group(1)!;
        return (start: start, end: end, insert: keep, selection: TextSelection.collapsed(offset: start + keep.length));
      }
      final String mark;
      if (match.group(8) != null) {
        mark = match.group(8)!;
      } else if (match.group(2) != null) {
        mark = '${match.group(2)}${match.group(3)}${match.group(4) == null ? '' : '[ ] '}';
      } else {
        mark = '${int.parse(match.group(5)!) + 1}${match.group(6)}${match.group(7)}';
      }
      final insert = '\n${match.group(1)}$mark';
      return (
        start: offset,
        end: end,
        insert: insert,
        selection: TextSelection.collapsed(offset: offset + insert.length),
      );
    }
  }
  final previous = before.trimRight();
  final opener = previous.isEmpty ? '' : previous.substring(previous.length - 1);
  // 游標正好夾在一對括號中間：拆成三行（CodeMirror 的 isBetweenBrackets，這時不拿掉後面的空白）。
  final left = column > 0 ? before[column - 1] : '';
  final right = offset < doc.length ? doc.text[offset] : '';
  if (_opening[left] == right) {
    final inner = '\n$indent$indentUnit';
    return (
      start: offset,
      end: offset,
      insert: '$inner\n$indent',
      selection: TextSelection.collapsed(offset: offset + inner.length),
    );
  }
  if ((_bracketed(language) && _opening.containsKey(opener)) ||
      (const {'yaml', 'python'}.contains(language) && opener == ':')) {
    indent += indentUnit;
  }
  // 游標在行首的空白裡：換行插在行首（CodeMirror：空白前面沒有字時從行首換）。
  final from = column > 0 && column < 100 && before.trim().isEmpty ? start : offset;
  final insert = '\n$indent';
  return (start: from, end: end, insert: insert, selection: TextSelection.collapsed(offset: from + insert.length));
}

/// 選取碰到的每一行。
({int first, int last}) _linesOf(CodeText doc, TextSelection selection) {
  final first = doc.lineOf(selection.start);
  var last = doc.lineOf(selection.end);
  // 選到下一行的行首（整行選取）時不算那一行。
  if (last > first && selection.end == doc.lineStart(last)) last--;
  return (first: first, last: last);
}

/// Tab：選取碰到的每一行行首加一層縮排（CodeMirror 的 indentMore），空白行也加。
CodeEdit indentMore(CodeText doc, TextSelection selection) {
  final lines = _linesOf(doc, selection);
  final start = doc.lineStart(lines.first);
  final end = doc.lineEnd(lines.last);
  final text = doc.text.substring(start, end).split('\n').map((line) => '$indentUnit$line').join('\n');
  // 選取的兩端照 CodeMirror 的對應：在行首的游標留在加進來的縮排前面。
  int shift(int offset) {
    final line = doc.lineOf(offset);
    if (line < lines.first) return offset;
    var added = math.min(line, lines.last + 1) - lines.first;
    if (line <= lines.last && offset > doc.lineStart(line)) added++;
    return offset + indentUnit.length * added;
  }

  return (
    start: start,
    end: end,
    insert: text,
    selection: TextSelection(baseOffset: shift(selection.baseOffset), extentOffset: shift(selection.extentOffset)),
  );
}

/// Shift+Tab：選取碰到的每一行行首退一層縮排（最多兩個空格或一個 Tab，CodeMirror 的 indentLess）。沒有可退的時是 null。
CodeEdit? indentLess(CodeText doc, TextSelection selection) {
  final lines = _linesOf(doc, selection);
  final start = doc.lineStart(lines.first);
  final end = doc.lineEnd(lines.last);
  final removed = <int>[];
  final out = <String>[];
  for (final line in doc.text.substring(start, end).split('\n')) {
    var cut = 0;
    if (line.startsWith('\t')) {
      cut = 1;
    } else {
      while (cut < indentUnit.length && cut < line.length && line.codeUnitAt(cut) == 0x20) {
        cut++;
      }
    }
    removed.add(cut);
    out.add(line.substring(cut));
  }
  if (removed.every((cut) => cut == 0)) return null;
  int shift(int offset) {
    final line = doc.lineOf(offset);
    if (line < lines.first) return offset;
    var moved = 0;
    for (var index = lines.first; index < math.min(line, lines.last + 1); index++) {
      moved += removed[index - lines.first];
    }
    if (line <= lines.last) {
      final column = offset - doc.lineStart(line);
      moved += math.min(column, removed[line - lines.first]);
    }
    return offset - moved;
  }

  return (
    start: start,
    end: end,
    insert: out.join('\n'),
    selection: TextSelection(baseOffset: shift(selection.baseOffset), extentOffset: shift(selection.extentOffset)),
  );
}

/// 退格（沒有選取）：游標夾在一對括號、引號中間時兩個一起刪（closeBrackets 的 deleteBracketPair，排在前面）；在行首的
/// 空白裡時退到上一層縮排的位置（CodeMirror 的 deleteCharBackward）。不是這兩種時是 null（照一般的退格刪一個字）。
CodeEdit? backspaceAt(CodeText doc, int offset) {
  if (offset == 0) return null;
  if (offset < doc.length) {
    final left = doc.text[offset - 1];
    final right = doc.text[offset];
    if (_opening[left] == right || (_quotes.contains(left) && left == right)) {
      return (start: offset - 1, end: offset + 1, insert: '', selection: TextSelection.collapsed(offset: offset - 1));
    }
  }
  final start = doc.lineStart(doc.lineOf(offset));
  final before = doc.text.substring(start, offset);
  if (before.isNotEmpty && before.trim().isEmpty && before.endsWith(' ')) {
    var drop = before.length % indentUnit.length;
    if (drop == 0) drop = indentUnit.length;
    var from = offset;
    for (var index = 0; index < drop && from > start && doc.text.codeUnitAt(from - 1) == 0x20; index++) {
      from--;
    }
    if (offset - from > 1) {
      return (start: from, end: offset, insert: '', selection: TextSelection.collapsed(offset: from));
    }
  }
  return null;
}

const _quotes = {"'", '"'};

/// 左括號後面接著這些字（或空白、行尾）時才自動補上右括號（closeBrackets 的 before）。
const _closeBefore = ')]}:;>';

final _word = RegExp(r'[\p{L}\p{N}_]', unicode: true);

bool _wordChar(String char) => char.isNotEmpty && _word.hasMatch(char);

/// 打了一個字 [char]（沒有在組字）：要不要自動補上另一半、跳過自動補上的那一半、把選取包起來（closeBrackets）。
/// [closers] 是自動補上、還留在原處的右半的位置。不用特別處理時是 null。
CodeEdit? typeBracket(CodeText doc, TextSelection selection, String char, {Set<int> closers = const {}}) {
  final quote = _quotes.contains(char);
  final closing = _opening[char] ?? (quote ? char : null);
  final offset = selection.start;
  final next = selection.end < doc.length ? doc.text[selection.end] : '';
  // 右半（右括號或引號）：後面正好是自動補上的同一個字，跳過去。
  if (selection.isCollapsed && next == char && (_closing.containsKey(char) || quote) && closers.contains(offset)) {
    return (start: offset, end: offset + 1, insert: char, selection: TextSelection.collapsed(offset: offset + 1));
  }
  if (closing == null) return null;
  // 選了一段：用括號、引號包起來，選取跟著裡面的字。
  if (!selection.isCollapsed) {
    final inside = doc.text.substring(selection.start, selection.end);
    final base = selection.baseOffset + 1;
    final extent = selection.extentOffset + 1;
    return (
      start: selection.start,
      end: selection.end,
      insert: '$char$inside$closing',
      selection: TextSelection(baseOffset: base, extentOffset: extent),
    );
  }
  if (quote) {
    // 引號：後面是字、前面是字（英文的縮寫、識別字）時不補。
    final previous = offset > 0 ? doc.text[offset - 1] : '';
    if (_wordChar(next) || _wordChar(previous)) return null;
  } else if (next.isNotEmpty && next != '\n' && !_space(next.codeUnitAt(0)) && !_closeBefore.contains(next)) {
    return null;
  }
  return (start: offset, end: offset, insert: '$char$closing', selection: TextSelection.collapsed(offset: offset + 1));
}

/// 配對的括號：[start] 是游標旁的那一個，[end] 是找到的另一個（找到文件頭尾都沒有時是 null），[matched] 是兩個是不是
/// 同一種（`(` 配 `]` 是 false，標成紅底）。
typedef BracketMatch = ({int start, int? end, bool matched});

const _brackets = '()[]{}';

/// 游標旁的括號與它配對的那一個（bracketMatching，照 CodeMirror 的順序：游標前面的右括號、游標前面的左括號、游標後面的
/// 左括號、游標後面的右括號；最多找 10000 字，超過時是 null）。[same] 判斷兩個位置是不是同一類（都在字串、註解裡或都
/// 不在）：只跟同一類的括號配對（CodeMirror 比語法樹的 token 種類）。
BracketMatch? matchBracket(String text, int offset, {bool Function(int a, int b)? same}) {
  BracketMatch? scan(int at, int direction) {
    if (at < 0 || at >= text.length) return null;
    final kind = _brackets.indexOf(text[at]);
    // 往後找要從左括號開始，往前找要從右括號開始。
    if (kind < 0 || (kind.isEven) != (direction > 0)) return null;
    var depth = 0;
    var distance = 0;
    for (var index = at; index >= 0 && index < text.length; index += direction) {
      if (distance++ > 10000) return null;
      final found = _brackets.indexOf(text[index]);
      if (found < 0 || (same != null && !same(at, index))) continue;
      if ((found.isEven) == (direction > 0)) {
        depth++;
      } else if (depth == 1) {
        return (start: at, end: index, matched: found >> 1 == kind >> 1);
      } else {
        depth--;
      }
    }
    return (start: at, end: null, matched: false);
  }

  return scan(offset - 1, -1) ?? scan(offset - 1, 1) ?? scan(offset, 1) ?? scan(offset, -1);
}

/// 一段選取在整份文件裡的範圍（`start` ≤ `end`）。
TextRange rangeOf(TextSelection selection) => TextRange(start: selection.start, end: selection.end);
