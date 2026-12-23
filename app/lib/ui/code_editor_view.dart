// 程式碼編輯器（code_editor.dart）的畫面：照網頁端 CodeMirror 的排法自己畫（FileEditor.tsx 的 look 與 fileEditor.css）。
// - 左邊一欄行號（右對齊，code-fg 45%，左 5 右 3 的內距、至少 20 寬）、一欄摺疊記號的位置（App 還沒有摺疊，空著）、右邊
//   一條 code-border 的線；右邊是程式碼，上下各留 4，每一行左 6 右 2，照寬度換行（lineWrapping）。
// - 目前那一行（游標所在的整行，含換行出來的幾列）在行號與程式碼兩邊都鋪 code-fg 6% 的底；選取鋪在字的後面，跨行時中間
//   補滿；搜尋到的字、相同的字、配對的括號照字的高度鋪底；游標寬 1、跟字一樣高。
// - 每一行各自排版（TextPainter），只排看得到的那幾行與附近的；其他行先照等寬字估高度，之後在空檔量好、量到畫面上面
//   的行時把捲動位置補回來，畫面不跳（CodeMirror 的 heightmap 也是先估再量）。
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../logic/code_document.dart';
import '../plugins/code_highlight/highlight.dart' show HlKind;
import '../plugins/code_highlight/spans.dart' show hlColor;
import '../theme/theme.dart';

/// 畫在字後面的幾段底色（搜尋到的、相同的字、配對的括號）。
class CodeMarks {
  const CodeMarks({this.search = const [], this.current, this.same = const [], this.bracket});

  static const none = CodeMarks();

  final List<TextRange> search;
  final TextRange? current;
  final List<TextRange> same;
  final BracketMatch? bracket;
}

/// 編輯器的排法與顏色（照網頁端的 CSS 像素乘 [k]）。
class CodeLook {
  const CodeLook({required this.style, required this.k, required this.colors});

  /// 程式碼的字（等寬、字級、行高、code-fg）。
  final TextStyle style;
  final double k;
  final TapColors colors;

  @override
  bool operator ==(Object other) => other is CodeLook && other.style == style && other.k == k && other.colors == colors;

  @override
  int get hashCode => Object.hash(style, k, colors);
}

/// 每一行的排版快取的鍵：行的字、上色、組字。
typedef _LineKey = (String text, String marks, int composeStart, int composeEnd);

class CodeEditorView extends LeafRenderObjectWidget {
  const CodeEditorView({
    super.key,
    required this.controller,
    required this.offset,
    required this.look,
    required this.focused,
    required this.caretOn,
    required this.marks,
    required this.showRangeCaret,
  });

  final CodeEditorControllerBase controller;
  final ViewportOffset offset;
  final CodeLook look;
  final bool focused;
  final bool caretOn;
  final CodeMarks marks;
  final bool showRangeCaret;

  @override
  RenderCodeEditor createRenderObject(BuildContext context) => RenderCodeEditor(
    controller: controller,
    viewport: offset,
    look: look,
    focused: focused,
    caretOn: caretOn,
    marks: marks,
    showRangeCaret: showRangeCaret,
  );

  @override
  void updateRenderObject(BuildContext context, RenderCodeEditor renderObject) {
    renderObject
      ..controller = controller
      ..viewport = offset
      ..look = look
      ..focused = focused
      ..caretOn = caretOn
      ..marks = marks
      ..showRangeCaret = showRangeCaret;
  }
}

/// 畫面要從控制器拿的東西（控制器在 code_editor.dart）。
abstract class CodeEditorControllerBase extends ChangeNotifier {
  CodeText get doc;
  TextSelection get selection;
  TextRange get composing;
  int get revision;

  /// 某一段的上色。
  List<({int start, int end, HlKind? kind, bool italic, bool bold})> tokensWithin(int from, int to);

  /// [since] 之後改了哪幾行（第一行、改之前的最後一行、改之後的最後一行）；記錄不夠舊時是 null（全部重估）。
  List<({int first, int oldLast, int newLast})>? lineChangesSince(int since);
}

/// 字型換了（Flutter 網頁版向後端要的後備字型到了：打包的字型沒有的字，「❯」「⏸」、表情這類）時，自己快取的每一行排版、
/// 行號與量字的結果都是後備字型還沒到時排的，那幾個字一直是空白：[RelayoutWhenSystemFontsChangeMixin] 在字型換了的下一格
/// 叫 [systemFontsDidChange]，整份丟掉、高度重新估再量（與 terminal_view.dart 同樣做法）。
class RenderCodeEditor extends RenderBox with RelayoutWhenSystemFontsChangeMixin {
  RenderCodeEditor({
    required this._controller,
    required ViewportOffset viewport,
    required this._look,
    required this._focused,
    required this._caretOn,
    required this._marks,
    required this._showRangeCaret,
  }) : _offset = viewport;

  CodeEditorControllerBase _controller;
  CodeEditorControllerBase get controller => _controller;
  set controller(CodeEditorControllerBase value) {
    if (value == _controller) return;
    if (attached) _controller.removeListener(_changed);
    _controller = value;
    if (attached) _controller.addListener(_changed);
    _resetLines();
    markNeedsLayout();
  }

  ViewportOffset _offset;
  ViewportOffset get viewport => _offset;
  set viewport(ViewportOffset value) {
    if (value == _offset) return;
    if (attached) _offset.removeListener(markNeedsLayout);
    _offset = value;
    if (attached) _offset.addListener(markNeedsLayout);
    markNeedsLayout();
  }

  CodeLook _look;
  set look(CodeLook value) {
    if (value == _look) return;
    _look = value;
    _metrics = null;
    _clearPainters();
    for (final painter in _numbers.values) {
      painter.dispose();
    }
    _numbers.clear();
    _resetLines();
    markNeedsLayout();
  }

  bool _focused;
  set focused(bool value) {
    if (value == _focused) return;
    _focused = value;
    markNeedsPaint();
  }

  bool _caretOn;
  set caretOn(bool value) {
    if (value == _caretOn) return;
    _caretOn = value;
    markNeedsPaint();
  }

  CodeMarks _marks;
  set marks(CodeMarks value) {
    if (identical(value, _marks)) return;
    _marks = value;
    markNeedsPaint();
  }

  bool _showRangeCaret;
  set showRangeCaret(bool value) {
    if (value == _showRangeCaret) return;
    _showRangeCaret = value;
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controller.addListener(_changed);
    _offset.addListener(markNeedsLayout);
  }

  @override
  void detach() {
    _controller.removeListener(_changed);
    _offset.removeListener(markNeedsLayout);
    super.detach();
  }

  @override
  void dispose() {
    _clearPainters();
    for (final painter in _numbers.values) {
      painter.dispose();
    }
    _numbers.clear();
    super.dispose();
  }

  @override
  void systemFontsDidChange() {
    _metrics = null;
    _clearPainters();
    for (final painter in _numbers.values) {
      painter.dispose();
    }
    _numbers.clear();
    _resetLines();
    super.systemFontsDidChange();
  }

  int _seenRevision = -1;

  void _changed() {
    if (_controller.revision != _seenRevision) {
      markNeedsLayout();
    } else {
      markNeedsPaint();
    }
  }

  // ---- 量字 ----

  /// 字型本身的量法：一個字寬（等寬）、字的上下（游標、搜尋的底照它高）、一列的高與基線。
  ({double advance, double ascent, double descent, double row, double baseline})? _metrics;

  ({double advance, double ascent, double descent, double row, double baseline}) get metrics {
    final cached = _metrics;
    if (cached != null) return cached;
    final style = _look.style;
    final bare = TextPainter(
      text: TextSpan(text: '0', style: style.copyWith(height: null)),
      textDirection: TextDirection.ltr,
    )..layout();
    final line = bare.computeLineMetrics().first;
    final advance = bare.width;
    bare.dispose();
    final row = TextPainter(
      text: TextSpan(text: '0', style: style),
      strutStyle: _strut,
      textDirection: TextDirection.ltr,
    )..layout();
    final height = row.height;
    final baseline = row.computeLineMetrics().first.baseline;
    row.dispose();
    return _metrics = (advance: advance, ascent: line.ascent, descent: line.descent, row: height, baseline: baseline);
  }

  StrutStyle get _strut => StrutStyle.fromTextStyle(_look.style, forceStrutHeight: true);

  double get _k => _look.k;
  double get _padTop => 4 * _k;
  double get _padLeft => 6 * _k;
  double get _padRight => 2 * _k;

  /// 行號那一欄：行數的位數個字寬加左右內距（5、3），至少 20。
  double get _numbersWidth {
    final digits = '${math.max(1, _controller.doc.lineCount)}'.length;
    return math.max(20 * _k, digits * metrics.advance + 8 * _k);
  }

  /// 摺疊記號那一欄（CodeMirror 的 foldGutter：一個字寬加左右各 1）。
  double get _foldWidth => metrics.advance + 2 * _k;

  /// 行號、摺疊記號與右邊的線加起來。
  double get gutterWidth => _numbersWidth + _foldWidth + _k;

  double get _textLeft => gutterWidth + _padLeft;
  double get _textWidth => math.max(1, size.width - gutterWidth - _padLeft - _padRight);

  // ---- 每一行的高度 ----

  /// 每一行的高度（量過的是真的，沒量過的照字寬估）與量過了沒有。
  var _heights = Float64List(0);
  var _measured = Uint8List(0);

  /// 每一行的上緣（不含上面的 4），最後一個是總高。
  var _tops = Float64List(1);
  var _topsDirty = true;
  double _laidWidth = -1;

  void _resetLines() {
    _heights = Float64List(0);
    _measured = Uint8List(0);
    _topsDirty = true;
    _seenRevision = -1;
  }

  /// 照控制器的改動調整每一行的高度：改到的那幾行換成估的，後面的往前、往後挪。記錄接不上時全部重估。
  void _syncLines() {
    final doc = _controller.doc;
    final changes = _seenRevision < 0 ? null : _controller.lineChangesSince(_seenRevision);
    var lines = _heights.length;
    for (final change in changes ?? const <({int first, int oldLast, int newLast})>[]) {
      lines += change.newLast - change.oldLast;
    }
    if (changes == null || lines != doc.lineCount) {
      _heights = Float64List(doc.lineCount);
      _measured = Uint8List(doc.lineCount);
      for (var line = 0; line < doc.lineCount; line++) {
        _heights[line] = _estimate(line);
      }
    } else {
      for (final change in changes) {
        final head = change.first;
        final added = change.newLast - change.first + 1;
        final tail = _heights.length - change.oldLast - 1;
        final heights = Float64List(head + added + tail);
        final measured = Uint8List(heights.length);
        heights.setRange(0, head, _heights);
        measured.setRange(0, head, _measured);
        heights.setRange(head + added, heights.length, _heights, change.oldLast + 1);
        measured.setRange(head + added, heights.length, _measured, change.oldLast + 1);
        _heights = heights;
        _measured = measured;
      }
      for (final change in changes) {
        for (var line = change.first; line <= change.newLast && line < _heights.length; line++) {
          _heights[line] = _estimate(line);
          _measured[line] = 0;
        }
      }
    }
    _seenRevision = _controller.revision;
    _topsDirty = true;
  }

  /// 沒量過的行先照等寬字估：英數一個字寬，中文這類寬字兩個字寬，Tab 四個。
  double _estimate(int line) {
    final doc = _controller.doc;
    final start = doc.lineStart(line);
    final end = doc.lineEnd(line);
    final width = _laidWidth > 0 ? _laidWidth : _textWidth;
    var columns = 0;
    for (var at = start; at < end; at++) {
      final unit = doc.text.codeUnitAt(at);
      if (unit >= 0xd800 && unit <= 0xdbff) continue;
      columns += unit == 0x09 ? 4 : (unit >= 0x1100 ? 2 : 1);
    }
    final rows = math.max(1, (columns * metrics.advance / math.max(1, width)).ceil());
    return rows * metrics.row;
  }

  void _computeTops() {
    if (!_topsDirty && _tops.length == _heights.length + 1) return;
    final tops = Float64List(_heights.length + 1);
    var y = 0.0;
    for (var line = 0; line < _heights.length; line++) {
      tops[line] = y;
      y += _heights[line];
    }
    tops[_heights.length] = y;
    _tops = tops;
    _topsDirty = false;
  }

  /// 內容的總高（上下各 4）。
  double get contentHeight => _tops.last + _padTop * 2;

  /// 在 [y]（內容座標，不含上面的 4）的那一行。
  int lineAtY(double y) {
    var low = 0;
    var high = _heights.length - 1;
    if (high < 0) return 0;
    while (low < high) {
      final middle = (low + high + 1) >> 1;
      if (_tops[middle] <= y) {
        low = middle;
      } else {
        high = middle - 1;
      }
    }
    return low;
  }

  // ---- 每一行的排版 ----

  final _painters = <_LineKey, TextPainter>{};

  /// 測試用：排過幾次某一行、還有幾行沒量（打一個字不該重排整份）。
  @visibleForTesting
  int debugLayouts = 0;

  @visibleForTesting
  int get debugUnmeasured => _measured.where((measured) => measured == 0).length;
  static const _cacheSize = 400;

  void _clearPainters() {
    for (final painter in _painters.values) {
      painter.dispose();
    }
    _painters.clear();
  }

  _LineKey _keyOf(int line) {
    final doc = _controller.doc;
    final start = doc.lineStart(line);
    final end = doc.lineEnd(line);
    final tokens = _controller.tokensWithin(start, end);
    final marks = StringBuffer();
    for (final token in tokens) {
      marks
        ..write(token.start - start)
        ..write(',')
        ..write(token.end - start)
        ..write(',')
        ..write(token.kind?.index ?? -1)
        ..write(token.italic ? 'i' : '')
        ..write(token.bold ? 'b' : '')
        ..write(';');
    }
    final composing = _controller.composing;
    final composed = composing.isValid && !composing.isCollapsed && composing.start >= start && composing.end <= end;
    return (
      doc.text.substring(start, end),
      marks.toString(),
      composed ? composing.start - start : -1,
      composed ? composing.end - start : -1,
    );
  }

  /// 第 [line] 行排好的字（照寬度換行）。
  TextPainter painterOf(int line) {
    final key = _keyOf(line);
    final cached = _painters.remove(key);
    if (cached != null) {
      _painters[key] = cached;
      return cached;
    }
    final tabs = <PlaceholderDimensions>[];
    final painter = TextPainter(text: _spanOf(line, key, tabs), strutStyle: _strut, textDirection: TextDirection.ltr);
    if (tabs.isNotEmpty) painter.setPlaceholderDimensions(tabs);
    painter.layout(maxWidth: _textWidth);
    debugLayouts++;
    _painters[key] = painter;
    if (_painters.length > _cacheSize) {
      final oldest = _painters.keys.first;
      _painters.remove(oldest)?.dispose();
    }
    return painter;
  }

  /// 一行的字照上色、組字切成幾段。Tab 換成一個佔位（同樣一個字），寬度到下一個 4 欄的位置（CodeMirror 的 tab-size 4；
  /// 排版本身把 Tab 當一個空白寬），佔位的大小放進 [tabs]。
  TextSpan _spanOf(int line, _LineKey key, List<PlaceholderDimensions> tabs) {
    final doc = _controller.doc;
    final start = doc.lineStart(line);
    final text = key.$1;
    final colors = _look.colors;
    final cuts = <int>{0, text.length};
    final tokens = _controller.tokensWithin(start, start + text.length);
    for (final token in tokens) {
      cuts
        ..add(token.start - start)
        ..add(token.end - start);
    }
    if (key.$3 >= 0) {
      cuts
        ..add(key.$3)
        ..add(key.$4);
    }
    final sorted = cuts.toList()..sort();
    final children = <InlineSpan>[];
    var tokenIndex = 0;
    for (var index = 0; index + 1 < sorted.length; index++) {
      final from = sorted[index];
      final to = sorted[index + 1];
      if (to <= from) continue;
      while (tokenIndex < tokens.length && tokens[tokenIndex].end - start <= from) {
        tokenIndex++;
      }
      final token = tokenIndex < tokens.length && tokens[tokenIndex].start - start <= from ? tokens[tokenIndex] : null;
      final composing = key.$3 >= 0 && from >= key.$3 && to <= key.$4;
      TextStyle? style;
      if (token != null || composing) {
        style = TextStyle(
          color: token?.kind == null ? null : hlColor(token!.kind!, colors),
          fontStyle: token != null && token.italic ? FontStyle.italic : null,
          fontWeight: token != null && token.bold ? FontWeight.w600 : null,
          fontVariations: token != null && token.bold ? const [FontVariation('wght', 600)] : null,
          decoration: composing ? TextDecoration.underline : null,
        );
      }
      final piece = text.substring(from, to);
      if (!piece.contains('\t')) {
        children.add(TextSpan(text: piece, style: style));
        continue;
      }
      var at = 0;
      for (var tab = piece.indexOf('\t'); tab >= 0; tab = piece.indexOf('\t', at)) {
        if (tab > at) children.add(TextSpan(text: piece.substring(at, tab), style: style));
        final column = _columnAt(text, from + tab);
        tabs.add(
          PlaceholderDimensions(
            size: Size((4 - column % 4) * metrics.advance, metrics.ascent + metrics.descent),
            alignment: PlaceholderAlignment.baseline,
            baseline: TextBaseline.alphabetic,
            baselineOffset: metrics.ascent,
          ),
        );
        children.add(
          const WidgetSpan(
            alignment: PlaceholderAlignment.baseline,
            baseline: TextBaseline.alphabetic,
            child: SizedBox.shrink(),
          ),
        );
        at = tab + 1;
      }
      if (at < piece.length) children.add(TextSpan(text: piece.substring(at), style: style));
    }
    return TextSpan(style: _look.style, children: children);
  }

  /// [offset] 前面有幾欄（Tab 跳到下一個 4 的倍數，CodeMirror 的 countColumn）。
  static int _columnAt(String text, int offset) {
    var column = 0;
    for (var index = 0; index < offset; index++) {
      column = text.codeUnitAt(index) == 0x09 ? column + 4 - column % 4 : column + 1;
    }
    return column;
  }

  // ---- 排版 ----

  @override
  bool get sizedByParent => true;

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  void performLayout() {
    if (_laidWidth != _textWidth) {
      _laidWidth = _textWidth;
      _clearPainters();
      _resetLines();
    }
    if (_seenRevision != _controller.revision || _heights.length != _controller.doc.lineCount) _syncLines();
    _computeTops();
    // 看得到的行（與上下各半個畫面）量好；量到畫面上面的行時把捲動位置補回來。捲動位置因為總高變了被改過時再排一次。
    for (var pass = 0; pass < 4; pass++) {
      _measureAround();
      _offset.applyViewportDimension(size.height);
      if (_offset.applyContentDimensions(0, math.max(0.0, contentHeight - size.height))) break;
    }
    _scheduleMeasure();
  }

  /// 量看得到的行與上下各半個畫面。
  void _measureAround() {
    final scroll = _offset.hasPixels ? _offset.pixels : 0.0;
    final from = lineAtY(math.max(0, scroll - _padTop - size.height / 2));
    final to = lineAtY(scroll - _padTop + size.height * 1.5);
    final firstVisible = lineAtY(math.max(0, scroll - _padTop));
    var shifted = 0.0;
    var changed = false;
    for (var line = from; line <= to && line < _heights.length; line++) {
      if (_measured[line] == 1) continue;
      final height = painterOf(line).height;
      _measured[line] = 1;
      if (height != _heights[line]) {
        if (line < firstVisible) shifted += height - _heights[line];
        _heights[line] = height;
        changed = true;
      }
    }
    if (!changed) return;
    _topsDirty = true;
    _computeTops();
    if (shifted != 0 && _offset.hasPixels) _offset.correctBy(shifted);
  }

  var _measureScheduled = false;

  /// 在空檔把還沒量的行量好（每一格最多 4 毫秒）：總高越來越準，捲軸不跳。
  void _scheduleMeasure() {
    if (_measureScheduled || !_measured.contains(0)) return;
    _measureScheduled = true;
    SchedulerBinding.instance.scheduleTask(_measureSome, Priority.idle);
  }

  void _measureSome() {
    _measureScheduled = false;
    if (!attached) return;
    final watch = Stopwatch()..start();
    final scroll = _offset.hasPixels ? _offset.pixels : 0.0;
    final firstVisible = lineAtY(math.max(0, scroll - _padTop));
    var shifted = 0.0;
    var changed = false;
    for (var line = 0; line < _heights.length && watch.elapsedMicroseconds < 4000; line++) {
      if (_measured[line] == 1) continue;
      final height = painterOf(line).height;
      _measured[line] = 1;
      if (height != _heights[line]) {
        if (line < firstVisible) shifted += height - _heights[line];
        _heights[line] = height;
        changed = true;
      }
    }
    if (changed) {
      _topsDirty = true;
      if (shifted != 0 && _offset.hasPixels) _offset.correctBy(shifted);
      markNeedsLayout();
    } else {
      _scheduleMeasure();
    }
  }

  // ---- 位置 ----

  double get _scroll => _offset.hasPixels ? _offset.pixels : 0;

  /// 第 [line] 行的上緣（畫面座標）。
  double lineTop(int line) {
    _computeTops();
    return _padTop + _tops[math.min(line, _tops.length - 1)] - _scroll;
  }

  /// 在畫面座標 [point] 的位置（整份文件的位置）。
  TextPosition positionAt(Offset point) {
    final doc = _controller.doc;
    _computeTops();
    final y = point.dy + _scroll - _padTop;
    if (y < 0) return const TextPosition(offset: 0);
    if (y >= _tops.last) return TextPosition(offset: doc.length);
    final line = lineAtY(y);
    final painter = painterOf(line);
    final local = painter.getPositionForOffset(Offset(point.dx - _textLeft, y - _tops[line]));
    final start = doc.lineStart(line);
    return TextPosition(offset: math.min(start + local.offset, doc.lineEnd(line)), affinity: local.affinity);
  }

  /// [offset] 那一列的資料：所在的行、行裡的位置、列的上緣與基線（行裡的座標）。
  ({int line, double x, double rowTop, double baseline, double rowHeight}) _caretIn(TextPosition position) {
    final doc = _controller.doc;
    final offset = position.offset.clamp(0, doc.length);
    final line = doc.lineOf(offset);
    final painter = painterOf(line);
    final local = TextPosition(offset: offset - doc.lineStart(line), affinity: position.affinity);
    final caret = painter.getOffsetForCaret(local, Rect.zero);
    final rows = painter.computeLineMetrics();
    var row = rows.isEmpty ? null : rows.first;
    for (final candidate in rows) {
      final top = candidate.baseline - candidate.ascent;
      if (caret.dy + 0.5 >= top) row = candidate;
    }
    // 空的一行沒有列的資料：照一列的基線。
    final baseline = row?.baseline ?? metrics.baseline;
    final rowHeight = row?.height ?? metrics.row;
    final rowTop = row == null ? 0.0 : row.baseline - row.ascent;
    return (line: line, x: caret.dx, rowTop: rowTop, baseline: baseline, rowHeight: rowHeight);
  }

  /// 游標的方框（畫面座標）：寬 1、跟字一樣高。
  Rect caretRect(TextPosition position) {
    final caret = _caretIn(position);
    final top = lineTop(caret.line) + caret.baseline - metrics.ascent;
    return Rect.fromLTWH(_textLeft + caret.x, top, _k, metrics.ascent + metrics.descent);
  }

  /// [position] 那一列的方框（畫面座標，整列高、程式碼區的寬）。
  Rect rowRect(TextPosition position) {
    final caret = _caretIn(position);
    final top = lineTop(caret.line) + caret.rowTop;
    return Rect.fromLTRB(gutterWidth, top, size.width, top + caret.rowHeight);
  }

  /// [position] 往上（[forward] 為 false）或往下一列、照 [x] 對齊的位置；沒有上一列、下一列時是文件頭、尾。
  TextPosition verticalFrom(TextPosition position, double x, {required bool forward, int rows = 1}) {
    final rect = rowRect(position);
    final target = forward ? rect.bottom + metrics.row * (rows - 1) + 1 : rect.top - metrics.row * (rows - 1) - 1;
    final doc = _controller.doc;
    if (target + _scroll - _padTop < 0) return const TextPosition(offset: 0);
    if (target + _scroll - _padTop >= _tops.last) return TextPosition(offset: doc.length);
    return positionAt(Offset(x, target));
  }

  /// [position] 所在那一列（換行出來的那一段）的開頭與結尾。
  TextRange rowRange(TextPosition position) {
    final doc = _controller.doc;
    final offset = position.offset.clamp(0, doc.length);
    final line = doc.lineOf(offset);
    final start = doc.lineStart(line);
    final range = painterOf(line).getLineBoundary(TextPosition(offset: offset - start, affinity: position.affinity));
    return TextRange(start: start + range.start, end: start + range.end);
  }

  /// [offset] 所在的字（雙擊選字，照系統的斷詞）。
  TextRange wordAt(TextPosition position) {
    final doc = _controller.doc;
    final offset = position.offset.clamp(0, doc.length);
    final line = doc.lineOf(offset);
    final start = doc.lineStart(line);
    final end = doc.lineEnd(line);
    if (start == end) return TextRange.collapsed(start);
    final local = math.min(offset - start, end - start - 1);
    final range = painterOf(line).getWordBoundary(TextPosition(offset: local));
    return TextRange(start: start + range.start, end: start + range.end);
  }

  /// 選取的頭尾兩端（畫面座標）：把手、選單照它放。
  ({Rect start, Rect end}) selectionEnds(TextSelection selection) => (
    start: caretRect(TextPosition(offset: selection.start)),
    end: caretRect(TextPosition(offset: selection.end, affinity: TextAffinity.upstream)),
  );

  /// 看得到的程式碼範圍（畫面座標）。
  Rect get textBounds => Rect.fromLTRB(gutterWidth, 0, size.width, size.height);

  @override
  bool hitTestSelf(Offset position) => true;

  // ---- 畫 ----

  final _numbers = <String, TextPainter>{};

  TextPainter _numberOf(int line) {
    final text = '${line + 1}';
    return _numbers.putIfAbsent(text, () {
      if (_numbers.length > 600) {
        for (final painter in _numbers.values) {
          painter.dispose();
        }
        _numbers.clear();
      }
      return TextPainter(
        text: TextSpan(
          text: text,
          style: _look.style.copyWith(color: _gutterColor),
        ),
        strutStyle: _strut,
        textDirection: TextDirection.ltr,
      )..layout();
    });
  }

  Color get _gutterColor => _look.colors.codeFg.withValues(alpha: _look.colors.codeFg.a * 0.45);

  @override
  void paint(PaintingContext context, Offset offset) {
    final origin = offset;
    final canvas = context.canvas;
    final doc = _controller.doc;
    final colors = _look.colors;
    _computeTops();
    canvas.save();
    canvas.clipRect(origin & size);
    final scroll = _scroll;
    final first = lineAtY(math.max(0, scroll - _padTop));
    final last = lineAtY(scroll - _padTop + size.height);
    final selection = _controller.selection;
    final gutter = gutterWidth;
    final activeLine = selection.isValid ? doc.lineOf(selection.extentOffset.clamp(0, doc.length)) : -1;

    // 選取（字的後面；CodeMirror 的選取層在目前那一行的底下）。
    if (selection.isValid && !selection.isCollapsed) _paintSelection(canvas, origin, selection);

    // 目前那一行：行號那一欄與程式碼兩邊（code-fg 6%）。
    if (activeLine >= first && activeLine <= last) {
      final top = lineTop(activeLine);
      final paint = Paint()..color = colors.codeFg.withValues(alpha: colors.codeFg.a * 0.06);
      canvas
        ..drawRect(Rect.fromLTWH(origin.dx, origin.dy + top, gutter - _k, _heights[activeLine]), paint)
        ..drawRect(
          Rect.fromLTWH(origin.dx + gutter, origin.dy + top, size.width - gutter, _heights[activeLine]),
          paint,
        );
    }

    // 搜尋到的字、相同的字、配對的括號：照字的高度鋪底。
    _paintMarks(canvas, origin, first, last);

    for (var line = first; line <= last && line < doc.lineCount; line++) {
      final top = lineTop(line);
      painterOf(line).paint(canvas, origin + Offset(_textLeft, top));
      final number = _numberOf(line);
      number.paint(canvas, origin + Offset(_numbersWidth - 3 * _k - number.width, top));
    }

    // 行號右邊的線（整個高度）。
    canvas.drawRect(
      Rect.fromLTWH(origin.dx + gutter - _k, origin.dy, _k, size.height),
      Paint()..color = colors.codeBorder,
    );

    // 游標（有焦點、閃爍的亮的那一半）。
    if (_focused && _caretOn && selection.isValid && (selection.isCollapsed || _showRangeCaret)) {
      final rect = caretRect(TextPosition(offset: selection.extentOffset, affinity: selection.affinity));
      canvas.drawRect(rect.shift(origin), Paint()..color = colors.codeFg);
    }
    canvas.restore();
  }

  void _paintSelection(Canvas canvas, Offset origin, TextSelection selection) {
    final sel = _look.colors.selectionBg;
    final color = _focused ? sel : sel.withValues(alpha: sel.a * 0.5);
    final paint = Paint()..color = color;
    final left = _textLeft;
    final right = size.width - _padRight;
    final start = caretRect(TextPosition(offset: selection.start));
    final end = caretRect(TextPosition(offset: selection.end, affinity: TextAffinity.upstream));
    final startRow = rowRect(TextPosition(offset: selection.start));
    final endRow = rowRect(TextPosition(offset: selection.end, affinity: TextAffinity.upstream));
    if ((startRow.top - endRow.top).abs() < 0.5) {
      canvas.drawRect(Rect.fromLTRB(start.left, start.top, end.left, start.bottom).shift(origin), paint);
      return;
    }
    canvas
      ..drawRect(Rect.fromLTRB(start.left, start.top, right, start.bottom).shift(origin), paint)
      ..drawRect(Rect.fromLTRB(left, start.bottom, right, end.top).shift(origin), paint)
      ..drawRect(Rect.fromLTRB(left, end.top, end.left, end.bottom).shift(origin), paint);
  }

  void _paintMarks(Canvas canvas, Offset origin, int first, int last) {
    final doc = _controller.doc;
    if (doc.lineCount == 0) return;
    final from = doc.lineStart(first);
    final to = doc.lineEnd(math.min(last, doc.lineCount - 1));
    void mark(TextRange range, Color color) {
      if (range.end < from || range.start > to) return;
      final startLine = doc.lineOf(math.max(range.start, from));
      final endLine = doc.lineOf(math.min(range.end, to));
      final paint = Paint()..color = color;
      for (var line = startLine; line <= endLine; line++) {
        final lineStart = doc.lineStart(line);
        final a = math.max(range.start, lineStart) - lineStart;
        final b = math.min(range.end, doc.lineEnd(line)) - lineStart;
        if (b <= a) continue;
        final top = lineTop(line);
        for (final box in painterOf(line).getBoxesForSelection(
          TextSelection(baseOffset: a, extentOffset: b),
          boxHeightStyle: ui.BoxHeightStyle.tight,
        )) {
          canvas.drawRect(box.toRect().shift(origin + Offset(_textLeft, top)), paint);
        }
      }
    }

    final c = _look.colors;
    for (final range in _marks.same) {
      mark(range, c.success.withValues(alpha: 0.22));
    }
    for (final range in _marks.search) {
      mark(range, c.warning.withValues(alpha: 0.28));
    }
    if (_marks.current case final current?) mark(current, c.brand.withValues(alpha: 0.42));
    final bracket = _marks.bracket;
    if (_focused && bracket != null) {
      final color = bracket.matched ? c.link.withValues(alpha: 0.28) : c.destructive.withValues(alpha: 0.28);
      mark(TextRange(start: bracket.start, end: bracket.start + 1), color);
      if (bracket.end case final end?) mark(TextRange(start: end, end: end + 1), color);
    }
  }
}
