// 捲動區的選取：Flutter 3.47 的 Scrollable 選取代理把 local 的捲動距離直接加減到 global 座標，
// 外層有 UiScale 時偏差會隨捲動距離累積。直接登記清單內容，端點以捲動原點的 local 座標保存，
// 再由 RenderBox 轉回 global；自動捲動與新項目加入時的選取仍交給公開的框架元件。
//
// 後半（LazySelection…）給只建看得到的那幾列的清單用（大型改動的 diff、終端的閱讀版）：選取的兩端記成「第幾項的第幾個字」，
// 中間沒有建出來的內容照資料補齊，不必為了選取把捲過的每一列都留著。
import 'dart:async' show scheduleMicrotask;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show CharacterBoundary, ParagraphBoundary;
import 'package:flutter/widgets.dart';

/// 以觸點為中心在仍可捲動的方向上擴展 48px 作為自動捲動目標矩形，靠近可視區邊緣 48px 內即可平滑滾屏；
/// 已貼邊或不可捲動的方向不外擴，避免拖選首尾數行時誤觸發自動捲動。
Rect _autoScrollTarget(Offset position, ScrollableState scrollable) {
  final box = scrollable.context.findRenderObject() as RenderBox?;
  final pos = scrollable.position;
  if (box == null ||
      !box.hasSize ||
      box.size.isEmpty ||
      !pos.hasPixels ||
      !pos.hasContentDimensions ||
      pos.maxScrollExtent <= pos.minScrollExtent) {
    return Rect.fromLTWH(position.dx, position.dy, 0, 0);
  }
  final reverse = scrollable.axisDirection == AxisDirection.up;
  final canScrollUp = reverse ? pos.pixels < pos.maxScrollExtent - 0.5 : pos.pixels > pos.minScrollExtent + 0.5;
  final canScrollDown = reverse ? pos.pixels > pos.minScrollExtent + 0.5 : pos.pixels < pos.maxScrollExtent - 0.5;
  final visible = MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);
  final margin = math.min(48.0, visible.height / 3);
  final topPad = canScrollUp ? margin : 0.0;
  final bottomPad = canScrollDown ? margin : 0.0;
  return Rect.fromLTRB(position.dx, position.dy - topPad, position.dx, position.dy + bottomPad);
}

class ScrollSelectionDelegate extends StaticSelectionContainerDelegate {
  ScrollableState? _scrollable;
  ScrollPosition? _position;
  EdgeDraggingAutoScroller? _autoScroller;
  Offset? _start;
  Offset? _end;
  Offset? _pointer;
  var _startGranularity = TextGranularity.character;
  var _endGranularity = TextGranularity.character;
  bool? _activeStart;
  var _changing = false;
  var _startsInside = false;
  var _refreshing = false;
  var _scheduled = false;
  var _disposed = false;
  final _pressedPointers = <int, PointerDeviceKind>{};
  var _trackingPointers = false;

  /// 錨點是手指按下留的單點（只有電腦系統的觸控螢幕會留）：框架只讓滑鼠拖曳選字，手指接著滑動是捲動對話，
  /// 這時兩端都跟著內容走，不能把一端當成跟著手指，否則捲多遠就選多長。長按選字照詞計算，不在此列。
  var _resting = false;

  /// 僅在確有指標按住時才視為拖選中（未接入指標追蹤的純單元測試維持既有行為）。
  bool get _dragging => _changing && !_resting && (!_trackingPointers || _pressedPointers.isNotEmpty);

  bool get _touching => _pressedPointers.isNotEmpty && !_pressedPointers.containsValue(PointerDeviceKind.mouse);

  /// 目前是否仍有指標按下未放開。
  bool get hasPressedPointer => _pressedPointers.isNotEmpty;

  void pointerDown(int pointer, PointerDeviceKind kind) {
    _trackingPointers = true;
    _pressedPointers[pointer] = kind;
  }

  void pointerEnd(int pointer) {
    _pressedPointers.remove(pointer);
    if (_pressedPointers.isEmpty) _autoScroller?.stopAutoScroll();
  }

  void attach(ScrollableState state) {
    if (identical(state, _scrollable) && identical(state.position, _position)) return;
    _autoScroller?.stopAutoScroll();
    _position?.removeListener(_scrolled);
    _scrollable = state;
    _position = state.position..addListener(_scrolled);
    _autoScroller = EdgeDraggingAutoScroller(state, velocityScalar: 30);
  }

  set changing(bool value) {
    if (_changing && !value && _box != null && _pointer != null) {
      if (_activeStart == true) _start = _toOrigin(_pointer!);
      if (_activeStart == false) _end = _toOrigin(_pointer!);
    }
    _changing = value;
    if (!value) _autoScroller?.stopAutoScroll();
  }

  RenderBox? get _box => _scrollable?.mounted == true ? _scrollable!.context.findRenderObject() as RenderBox? : null;
  Offset get _origin => _scrollable?.deltaToScrollOrigin ?? Offset.zero;
  Offset _toOrigin(Offset global) => _box!.globalToLocal(global) + _origin;
  Offset _fromOrigin(Offset local) => _box!.localToGlobal(local - _origin);

  @override
  SelectionResult handleSelectionEdgeUpdate(SelectionEdgeUpdateEvent event) {
    // 已選好的保留項目可能不在 viewport 的繪製樹；重新用 global 座標選字會清掉它。
    // StaticSelection 新增項目時仍更新幾何，但不重新派送已完成的兩端。
    if (_refreshing && !_dragging) return SelectionResult.none;
    final box = _box;
    if (!_refreshing && box != null) {
      if (_start == null && _end == null) {
        _startsInside = (Offset.zero & box.size).contains(box.globalToLocal(event.globalPosition));
      }
      final isStart = event.type == SelectionEventType.startEdgeUpdate;
      _resting = _touching && event.granularity == TextGranularity.character;
      _pointer = _resting ? null : event.globalPosition;
      _activeStart = _resting ? null : isStart;
      if (isStart) {
        _start = _toOrigin(event.globalPosition);
        _startGranularity = event.granularity;
      } else {
        _end = _toOrigin(event.globalPosition);
        _endGranularity = event.granularity;
      }
    }
    final result = super.handleSelectionEdgeUpdate(event);
    if (!_refreshing && _dragging && _startsInside) {
      _autoScroller?.startAutoScrollIfNecessary(_autoScrollTarget(event.globalPosition, _scrollable!));
      if (_autoScroller?.scrolling ?? false) return SelectionResult.pending;
    }
    return result;
  }

  // 長按、全選與鍵盤延伸沒有兩次 edge event：從框架算好的幾何取得初始錨點。
  @override
  SelectionResult dispatchSelectionEvent(SelectionEvent event) {
    final result = super.dispatchSelectionEvent(event);
    if (_box != null &&
        event.type != SelectionEventType.startEdgeUpdate &&
        event.type != SelectionEventType.endEdgeUpdate &&
        event.type != SelectionEventType.clear) {
      if (event is SelectWordSelectionEvent) {
        _startGranularity = _endGranularity = TextGranularity.word;
        _startsInside = (Offset.zero & _box!.size).contains(_box!.globalToLocal(event.globalPosition));
      } else if (event is GranularlyExtendSelectionEvent) {
        if (event.isEnd) {
          _endGranularity = event.granularity == TextGranularity.word
              ? TextGranularity.word
              : TextGranularity.character;
        } else {
          _startGranularity = event.granularity == TextGranularity.word
              ? TextGranularity.word
              : TextGranularity.character;
        }
      } else {
        _startGranularity = _endGranularity = TextGranularity.character;
      }
      final geometry = value;
      Offset? anchor(SelectionPoint? point, TextGranularity granularity) {
        if (point == null) return null;
        // 單詞邊界的幾何點恰好落在字後方；探入選取側，重放時才不會把相鄰空白當成下一個單詞。
        final inside = granularity == TextGranularity.word
            ? switch (point.handleType) {
                TextSelectionHandleType.left => 0.01,
                TextSelectionHandleType.right => -0.01,
                TextSelectionHandleType.collapsed => 0.0,
              }
            : 0.0;
        return _toOrigin(
          MatrixUtils.transformPoint(getTransformTo(null), point.localPosition + Offset(inside, -point.lineHeight / 2)),
        );
      }

      _start = anchor(geometry.startSelectionPoint, _startGranularity);
      _end = anchor(geometry.endSelectionPoint, _endGranularity);
      _activeStart = null;
      _resting = false;
    }
    return result;
  }

  void _scrolled() {
    // 沒有選取錨點時不需要刷新幾何；一般捲動不應逐格遍歷整則回覆的所有段落。
    if (_start == null && _end == null && !_dragging) return;
    if (_scheduled) return;
    _scheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (_disposed || _box == null || (_start == null && _end == null && !_dragging)) return;
      // 拖動中的一端跟著滑鼠；另一端與已選好的範圍跟著內容捲動。
      _refreshEdges();
      layoutDidChange();
    });
  }

  void _refreshEdges() {
    if (_box == null) return;
    _refreshing = true;
    try {
      final dragging = _dragging;
      final start = dragging && _activeStart == true ? _pointer : (_start == null ? null : _fromOrigin(_start!));
      final end = dragging && _activeStart == false ? _pointer : (_end == null ? null : _fromOrigin(_end!));
      if (!dragging) {
        if (start != null) updateLastSelectionEdgeLocation(globalSelectionEdgeLocation: start, forEnd: false);
        if (end != null) updateLastSelectionEdgeLocation(globalSelectionEdgeLocation: end, forEnd: true);
        return;
      }
      if (start != null) {
        super.handleSelectionEdgeUpdate(
          SelectionEdgeUpdateEvent.forStart(globalPosition: start, granularity: _startGranularity),
        );
      }
      if (end != null) {
        super.handleSelectionEdgeUpdate(
          SelectionEdgeUpdateEvent.forEnd(globalPosition: end, granularity: _endGranularity),
        );
      }
    } finally {
      _refreshing = false;
    }
  }

  @override
  void didChangeSelectables() {
    _refreshEdges();
    _refreshing = true;
    try {
      super.didChangeSelectables();
    } finally {
      _refreshing = false;
    }
  }

  @override
  SelectionResult handleClearSelection(ClearSelectionEvent event) {
    _autoScroller?.stopAutoScroll();
    _changing = false;
    _start = _end = _pointer = null;
    _activeStart = null;
    _resting = false;
    _startGranularity = _endGranularity = TextGranularity.character;
    _startsInside = false;
    return super.handleClearSelection(event);
  }

  @override
  void dispose() {
    _disposed = true;
    _autoScroller?.stopAutoScroll();
    _position?.removeListener(_scrolled);
    super.dispose();
  }
}

/// 放在 Scrollable 的項目內，讓內容越過停用的 Scrollable 選取層，直接登記到同一份代理。
class ScrollSelectionScope extends StatefulWidget {
  const ScrollSelectionScope({super.key, required this.delegate, required this.child});

  final ScrollSelectionDelegate delegate;
  final Widget child;

  @override
  State<ScrollSelectionScope> createState() => _ScrollSelectionScopeState();
}

class _ScrollSelectionScopeState extends State<ScrollSelectionScope>
    with AutomaticKeepAliveClientMixin
    implements SelectionRegistrar {
  final _selectables = <Selectable>{};
  var _selected = false;
  var _scheduled = false;

  @override
  bool get wantKeepAlive => _selected;

  @override
  void add(Selectable selectable) {
    _selectables.add(selectable);
    selectable.addListener(_selectionChanged);
    widget.delegate.add(selectable);
    _selectionChanged();
  }

  @override
  void remove(Selectable selectable) {
    _selectables.remove(selectable);
    selectable.removeListener(_selectionChanged);
    widget.delegate.remove(selectable);
    _selectionChanged();
  }

  void _selectionChanged() {
    if (_scheduled) return;
    _scheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted) return;
      final selected = _selectables.any((selectable) => selectable.value.hasSelection);
      if (selected == _selected) return;
      _selected = selected;
      // 只保留仍被選取的項目；清除選取後回到原本的虛擬化，不為整段對話關掉惰性清單。
      updateKeepAlive();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    widget.delegate.attach(Scrollable.of(context));
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return SelectionRegistrarScope(registrar: this, child: widget.child);
  }

  @override
  void dispose() {
    for (final selectable in _selectables) {
      selectable.removeListener(_selectionChanged);
      widget.delegate.remove(selectable);
    }
    super.dispose();
  }
}

/// 惰性清單裡選得到的文字：還沒建出來的項目也知道內容。每一段要跟畫面上那一段字一模一樣，選取的位置才對得上。
abstract interface class LazySelectionText {
  /// 有幾個項目。
  int get length;

  /// 第 [index] 項裡的每一段字（由上到下、由左到右）；選不到字的項目是空的。
  List<String> textsAt(int index);

  /// 第 [index] 項的識別：清單重建、前面多了或少了項目時，照它認回同一項。
  Object idAt(int index);
}

/// 選取的一端：第幾項、那一項的第幾段、那一段的第幾個字。
class _LazyEdge {
  _LazyEdge(this.item, this.part, this.offset, [this.point]);

  final int item;
  final int part;
  final int offset;

  /// 指著那個字的一點（那一段自己的座標）：那一段捲出去再建出來時，照它選回同一個字。
  Offset? point;

  int compareTo(_LazyEdge other) => item != other.item
      ? item - other.item
      : part != other.part
      ? part - other.part
      : offset - other.offset;
}

/// 建出來的一段字。
typedef _LazyPiece = ({Selectable selectable, int item, int part, int length});

/// 惰性清單的選取。框架的做法只認得建出來的項目：全選只選到看得到的那幾列，捲過、回收的也會漏掉；留住所有選過的項目則會把
/// 整份清單都建出來。這裡只記兩端的位置，複製時照 [LazySelectionText] 取出完整的內容（每一段一行），建出來的項目再照兩端標示
/// 成選取的樣子。每一個有字的項目包一層 [LazySelectionItem]，整個清單包一層 [LazySelectionArea]。
class LazySelectionDelegate extends SelectionContainerDelegate with ChangeNotifier {
  LazySelectionDelegate(this._texts);

  LazySelectionText _texts;
  final _items = <_LazySelectionItemState>{};
  _LazyEdge? _start;
  _LazyEdge? _end;

  /// 連點兩下、長按選到的那個詞（或整段）：之後照詞拖動時它一直留在選取裡。
  ({_LazyEdge first, _LazyEdge last})? _origin;

  ScrollableState? _scrollable;
  ScrollPosition? _position;
  EdgeDraggingAutoScroller? _autoScroller;

  /// 正在拖動的那一端最後一次的位置：捲動時內容從指標底下移過，要重新算。沒有在拖動時是 null。
  SelectionEdgeUpdateEvent? _dragging;
  var _changing = false;
  final _pressed = <int, PointerDeviceKind>{};

  var _painting = false;
  var _scheduled = false;
  var _disposed = false;

  LayerLink? _startHandle;
  LayerLink? _endHandle;
  Selectable? _startOwner;
  Selectable? _endOwner;

  /// 清單的內容換了。[same] 是 false（換了一份文件）時清除選取；不然兩端照識別認回原來的那一項，那一項不在了或字變了才清除。
  void update(LazySelectionText texts, {bool same = true}) {
    final old = _texts;
    _texts = texts;
    if (_start == null && _end == null) return;
    _LazyEdge? moved(_LazyEdge edge) {
      final id = old.idAt(edge.item);
      var at = edge.item;
      if (at >= texts.length || texts.idAt(at) != id) {
        at = 0;
        while (at < texts.length && texts.idAt(at) != id) {
          at++;
        }
        if (at == texts.length) return null;
      }
      final now = texts.textsAt(at);
      if (edge.part >= now.length || now[edge.part] != old.textsAt(edge.item)[edge.part]) return null;
      return at == edge.item ? edge : _LazyEdge(at, edge.part, edge.offset, edge.point);
    }

    final start = _start == null || !same ? null : moved(_start!);
    final end = _end == null || !same ? null : moved(_end!);
    final origin = _origin;
    final first = origin == null ? null : moved(origin.first);
    final last = origin == null ? null : moved(origin.last);
    if (start == null || end == null) {
      _forget();
    } else {
      _start = start;
      _end = end;
      _origin = first == null || last == null ? null : (first: first, last: last);
    }
    _schedule();
  }

  /// 內容接著往下長，前面的被移除，或有幾項改寫了（終端的輸出）。[moved] 說原本的第幾項現在是第幾項，不在了是 null；同一項
  /// 只會在後面接上字，或前面少掉一截。兩端跟著原來的字走：那一項不在了時縮到選取裡還在的部分，全部不在了才清除，不會換成
  /// 別的字。正在拖動時不縮，起點留在原來的地方。
  void follow(LazySelectionText texts, int? Function(int item) moved) {
    final old = _texts;
    _texts = texts;
    final (start, end) = (_start ?? _end, _end ?? _start);
    if (start == null || end == null) return;
    final dragging = _dragging != null;

    _LazyEdge? same(_LazyEdge edge) {
      final at = moved(edge.item);
      if (at == null) return null;
      final now = _texts.textsAt(at)[edge.part].length;
      final cut = math.max(0, old.textsAt(edge.item)[edge.part].length - now);
      if (cut == 0 && at == edge.item) return edge;
      return _LazyEdge(at, edge.part, math.max(0, edge.offset - cut), cut == 0 ? edge.point : null);
    }

    // 那一項不在了：從最近一項還在的數過去，就是它原來的地方。前面的都被移除時是開頭。
    _LazyEdge? place(_LazyEdge edge) {
      int? item;
      for (var near = edge.item - 1; near >= 0 && item == null; near--) {
        if (moved(near) case final at?) item = at + edge.item - near;
      }
      for (var near = edge.item + 1; near < old.length && item == null; near++) {
        if (moved(near) case final at?) item = at + edge.item - near;
      }
      item ??= edge.item;
      if (item < 0) return _first;
      final at = _find(math.min(item, _texts.length - 1), 0, true);
      return at == null ? null : _LazyEdge(at.item, at.part, math.min(edge.offset, _textOf(at).length));
    }

    _LazyEdge? shrink(_LazyEdge edge, _LazyEdge other) {
      if (same(edge) case final kept?) return kept;
      final forward = edge.compareTo(other) <= 0;
      for (var item = edge.item; item != other.item;) {
        item += forward ? 1 : -1;
        if (moved(item) case final at?) return forward ? _find(at, 0, true) : _find(at + 1, -1, false);
      }
      return null;
    }

    final first = dragging ? same(start) ?? place(start) : shrink(start, end);
    final last = dragging ? same(end) ?? place(end) : shrink(end, start);
    if (first == null || last == null || first.compareTo(last) == 0 && start.compareTo(end) != 0 && !dragging) {
      _forget();
    } else {
      _start = first;
      _end = last;
      if (_origin case final origin?) {
        final head = same(origin.first) ?? (dragging ? place(origin.first) : null);
        final tail = same(origin.last) ?? (dragging ? place(origin.last) : null);
        _origin = head == null || tail == null ? null : (first: head, last: tail);
      }
    }
    _schedule();
  }

  void _forget() {
    _start = _end = _origin = _dragging = null;
    _autoScroller?.stopAutoScroll();
  }

  void _attach(ScrollableState state) {
    if (identical(state, _scrollable) && identical(state.position, _position)) return;
    _autoScroller?.stopAutoScroll();
    _position?.removeListener(_changed);
    _scrollable = state;
    _position = state.position..addListener(_changed);
    _autoScroller = EdgeDraggingAutoScroller(state, velocityScalar: 30);
  }

  void _pointerDown(PointerDownEvent event) => _pressed[event.pointer] = event.kind;

  // 按著子元件的按鈕放開時，外層的選取區不一定會收到結束：放開就不再跟著指標。
  void _pointerEnd(PointerEvent event) {
    _pressed.remove(event.pointer);
    if (_pressed.isEmpty) _rest();
  }

  void _status(bool changing) {
    _changing = changing;
    if (!changing) _rest();
  }

  void _rest() {
    _dragging = null;
    _autoScroller?.stopAutoScroll();
  }

  /// 捲動、項目建出來或回收、字重新排過：這一格排完版之後補上。沒有選取時不做任何事。
  void _changed() {
    if (_painting || (_start == null && _end == null)) return;
    _schedule();
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    // 每一段 Text 自己也有一層選取，換了字之後在這一格的收尾才更新完：等它們都更新完再標示。
    SchedulerBinding.instance.addPostFrameCallback((_) => scheduleMicrotask(_catchUp));
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  void _catchUp() {
    _scheduled = false;
    if (_disposed) return;
    if (_dragging case final event?) {
      _painting = true;
      _place(event);
    }
    _paint();
    _refresh();
  }

  /// 建出來的每一段字，照內容的順序。
  List<_LazyPiece> _pieces() {
    final items = _items.toList()..sort((a, b) => a.widget.index - b.widget.index);
    return [
      for (final item in items)
        if (item.widget.index < _texts.length)
          if (_texts.textsAt(item.widget.index) case final texts)
            for (final (part, selectable) in item._ordered().indexed)
              if (part < texts.length)
                (selectable: selectable, item: item.widget.index, part: part, length: texts[part].length),
    ];
  }

  _LazyPiece? _pieceOf(_LazyEdge? edge, List<_LazyPiece> pieces) =>
      edge == null ? null : pieces.where((piece) => piece.item == edge.item && piece.part == edge.part).firstOrNull;

  String _textOf(_LazyEdge edge) => _texts.textsAt(edge.item)[edge.part];

  /// 緊接在 [edge] 那一段後面（[forward]）或前面的那一段，位置在靠近 [edge] 的那一頭；沒有了是 null。
  _LazyEdge? _beside(_LazyEdge edge, bool forward) => _find(edge.item, edge.part + (forward ? 1 : -1), forward);

  _LazyEdge? _find(int item, int part, bool forward) {
    var texts = item >= 0 && item < _texts.length ? _texts.textsAt(item) : const <String>[];
    while (part < 0 || part >= texts.length) {
      item += forward ? 1 : -1;
      if (item < 0 || item >= _texts.length) return null;
      texts = _texts.textsAt(item);
      part = forward ? 0 : texts.length - 1;
    }
    return _LazyEdge(item, part, forward ? 0 : texts[part].length);
  }

  _LazyEdge? get _first => _find(0, 0, true);
  _LazyEdge? get _last => _find(_texts.length, -1, false);

  static Rect _rectOf(Selectable selectable) =>
      selectable.boundingBoxes.reduce((rect, other) => rect.expandToInclude(other));

  static Offset? _toLocal(Selectable selectable, Offset global) {
    final inverse = Matrix4.tryInvert(selectable.getTransformTo(null));
    return inverse == null ? null : MatrixUtils.transformPoint(inverse, global);
  }

  static int _order(_LazyPiece piece, _LazyEdge edge) =>
      piece.item != edge.item ? piece.item - edge.item : piece.part - edge.part;

  /// [global] 落在哪一段字上（[on]，[at] 是那一段的座標）。落在兩段之間、旁邊時 [on] 是 null、[beside] 是前一段的結尾；比第一段
  /// 還前面時是第一段的開頭。
  ({_LazyPiece? on, Offset? at, _LazyEdge? beside}) _hit(Offset global) {
    _LazyPiece? before;
    for (final piece in _pieces()) {
      final local = _toLocal(piece.selectable, global);
      if (local == null) continue;
      final result = SelectionUtils.getResultBasedOnRect(_rectOf(piece.selectable), local);
      if (result == SelectionResult.end) return (on: piece, at: local, beside: null);
      if (result == SelectionResult.previous) {
        before ??= (selectable: piece.selectable, item: piece.item, part: piece.part, length: 0);
        break;
      }
      before = piece;
    }
    return (on: null, at: null, beside: before == null ? null : _LazyEdge(before.item, before.part, before.length));
  }

  /// 把正在移動的那一端放到事件的位置；其他段落的樣子由 [_paint] 統一補上。
  void _place(SelectionEdgeUpdateEvent event) {
    final (:on, :at, :beside) = _hit(event.globalPosition);
    if (on == null && beside == null) return;
    final isEnd = event.type == SelectionEventType.endEdgeUpdate;
    final other = isEnd ? _start : _end;
    final origin = _origin ?? (other == null ? null : (first: other, last: other));
    if (event.granularity == TextGranularity.character || origin == null) {
      _origin = null;
      final moved = on == null ? beside! : _probe(on, event.globalPosition, at!);
      if (isEnd) {
        _end = moved;
      } else {
        _start = moved;
      }
      return;
    }
    // 照詞、照段拖動：原本選到的那個詞一直都在，另一端到指標所在的那個詞為止。
    // 停在一行右邊的空白時到那一行的結尾為止，不把最後一個詞算進去。
    final range = on == null
        ? (beside!, beside)
        : _inked(on.selectable).contains(at!)
        ? _boundary(on, event.globalPosition, event.granularity)
        : (_probe(on, event.globalPosition, at), _probe(on, event.globalPosition, at));
    if (range == null) return;
    final (first, last) = range;
    final back = first.compareTo(origin.first) < 0;
    final fixed = back ? origin.last : origin.first;
    final moving = back
        ? first
        : last.compareTo(origin.last) < 0
        ? origin.last
        : last;
    _start = isEnd ? fixed : moving;
    _end = isEnd ? moving : fixed;
  }

  /// [global]（那一段的座標是 [at]）最接近哪個字。
  _LazyEdge _probe(_LazyPiece piece, Offset global, Offset at) {
    piece.selectable
      ..dispatchSelectionEvent(SelectionEdgeUpdateEvent.forStart(globalPosition: global))
      ..dispatchSelectionEvent(SelectionEdgeUpdateEvent.forEnd(globalPosition: global));
    return _LazyEdge(piece.item, piece.part, piece.selectable.getSelection()?.endOffset ?? 0, at);
  }

  /// 真的有字的範圍（[_rectOf] 是整個方塊，右邊可能是空白）。
  static Rect _inked(Selectable selectable) {
    selectable.dispatchSelectionEvent(const SelectAllSelectionEvent());
    final rects = selectable.value.selectionRects;
    // 清掉：指標已經在選取裡時，框架選詞不會改變選取。
    selectable.dispatchSelectionEvent(const ClearSelectionEvent());
    return rects.isEmpty ? Rect.zero : rects.reduce((rect, other) => rect.expandToInclude(other));
  }

  /// [global] 所在的那個詞（或整段）的頭尾。
  (_LazyEdge, _LazyEdge)? _boundary(_LazyPiece piece, Offset global, TextGranularity granularity) {
    piece.selectable.dispatchSelectionEvent(
      granularity == TextGranularity.paragraph
          ? SelectParagraphSelectionEvent(globalPosition: global)
          : SelectWordSelectionEvent(globalPosition: global),
    );
    final range = piece.selectable.getSelection();
    if (range == null) return null;
    final value = piece.selectable.value;
    return (
      _LazyEdge(piece.item, piece.part, range.startOffset, _middle(value.startSelectionPoint)),
      _LazyEdge(piece.item, piece.part, range.endOffset, _middle(value.endSelectionPoint)),
    );
  }

  static Offset? _middle(SelectionPoint? point) =>
      point == null ? null : point.localPosition - Offset(0, point.lineHeight / 2);

  /// 把建出來的每一段標示成兩端之間該有的樣子。
  void _paint() {
    final (start, end) = (_start, _end);
    final reversed = start != null && end != null && start.compareTo(end) > 0;
    final (low, high) = reversed ? (end, start) : (start, end);
    _painting = true;
    try {
      for (final piece in _pieces()) {
        if (low == null || high == null || _order(piece, low) < 0 || _order(piece, high) > 0) {
          if (piece.selectable.value.status != SelectionStatus.none) {
            piece.selectable.dispatchSelectionEvent(const ClearSelectionEvent());
          }
          continue;
        }
        _select(
          piece,
          _order(piece, start!) == 0 ? start : _LazyEdge(piece.item, piece.part, reversed ? piece.length : 0),
          _order(piece, end!) == 0 ? end : _LazyEdge(piece.item, piece.part, reversed ? 0 : piece.length),
        );
      }
    } finally {
      _painting = false;
    }
  }

  void _select(_LazyPiece piece, _LazyEdge from, _LazyEdge to) {
    final now = piece.selectable.getSelection();
    if (now != null && now.startOffset == from.offset && now.endOffset == to.offset) return;
    piece.selectable.dispatchSelectionEvent(const SelectAllSelectionEvent());
    if (from.offset != 0) _move(piece, from, isEnd: false);
    if (to.offset != piece.length) _move(piece, to, isEnd: true);
  }

  /// 把一段字的一端移到 [edge]。
  void _move(_LazyPiece piece, _LazyEdge edge, {required bool isEnd}) {
    final selectable = piece.selectable;
    int? at() => isEnd ? selectable.getSelection()?.endOffset : selectable.getSelection()?.startOffset;
    final rect = _rectOf(selectable);
    final point = edge.offset == 0
        ? rect.topLeft - const Offset(1, 1)
        : edge.offset == piece.length
        ? rect.bottomRight + const Offset(1, 1)
        : edge.point;
    if (point != null) {
      final transform = selectable.getTransformTo(null);
      // 折行處的字尾剛好在右緣上，框架會當成整段的結尾：往回半個點再試一次。
      for (final nudge in const [Offset.zero, Offset(-0.5, 0)]) {
        final global = MatrixUtils.transformPoint(transform, point + nudge);
        selectable.dispatchSelectionEvent(
          isEnd
              ? SelectionEdgeUpdateEvent.forEnd(globalPosition: global)
              : SelectionEdgeUpdateEvent.forStart(globalPosition: global),
        );
        if (at() == edge.offset) return;
      }
    }
    // 沒有記到位置（鍵盤延伸），或寬度變了、折行不同：一個字一個字移過去。特別長的一行不逐字移，那一行整行標示。
    for (var step = 0; step < 2000; step++) {
      final now = at();
      if (now == null || now == edge.offset) break;
      final forward = now < edge.offset;
      selectable.dispatchSelectionEvent(
        GranularlyExtendSelectionEvent(forward: forward, isEnd: isEnd, granularity: TextGranularity.character),
      );
      if (at() == now || (at()! < edge.offset) != forward) break;
    }
    edge.point = _middle(isEnd ? selectable.value.endSelectionPoint : selectable.value.startSelectionPoint);
  }

  @override
  SelectionResult dispatchSelectionEvent(SelectionEvent event) {
    var result = SelectionResult.none;
    _painting = true;
    try {
      switch (event) {
        case SelectionEdgeUpdateEvent():
          // 只有滑鼠拖曳與照詞（長按）的拖動跟著指標；手指按下留的單點接著是捲動內容，兩端留在原處。
          final resting =
              event.granularity == TextGranularity.character &&
              _pressed.isNotEmpty &&
              !_pressed.containsValue(PointerDeviceKind.mouse);
          _dragging = resting ? null : event;
          _place(event);
          result = SelectionResult.end;
          if (!resting && _changing && _scrollable?.mounted == true) {
            _autoScroller?.startAutoScrollIfNecessary(_autoScrollTarget(event.globalPosition, _scrollable!));
            if (_autoScroller?.scrolling ?? false) result = SelectionResult.pending;
          }
        case SelectWordSelectionEvent(:final globalPosition):
          _choose(globalPosition, TextGranularity.word);
        case SelectParagraphSelectionEvent(:final globalPosition):
          _choose(globalPosition, TextGranularity.paragraph);
        case SelectAllSelectionEvent():
          _forget();
          _start = _first;
          _end = _last;
        case GranularlyExtendSelectionEvent():
          _extend(event);
          result = SelectionResult.end;
        case DirectionallyExtendSelectionEvent():
          _extendLine(event);
          result = SelectionResult.end;
        default:
          _forget();
      }
    } finally {
      _painting = false;
    }
    _paint();
    _refresh();
    return result;
  }

  /// 選 [global] 所在的詞或整段；不在字上時選最近的一段裡的。
  void _choose(Offset global, TextGranularity granularity) {
    _LazyPiece? nearest;
    var distance = double.infinity;
    for (final piece in _pieces()) {
      final local = _toLocal(piece.selectable, global);
      if (local == null) continue;
      for (final box in piece.selectable.boundingBoxes) {
        final gap = Offset(
          local.dx - local.dx.clamp(box.left, box.right),
          local.dy - local.dy.clamp(box.top, box.bottom),
        ).distanceSquared;
        if (gap < distance) {
          distance = gap;
          nearest = piece;
        }
      }
    }
    if (nearest == null) return;
    // 按在已經選取的範圍裡：框架不改變選取，整段留著（長按叫出選單）。
    final was = nearest.selectable.getSelection();
    final range = _boundary(nearest, global, granularity);
    if (range == null || was != null && was == nearest.selectable.getSelection()) return;
    final (first, last) = range;
    _dragging = null;
    _start = first;
    _end = last;
    _origin = (first: first, last: last);
  }

  /// 還沒有選取時鍵盤從頭（往後）或從尾（往前）開始。
  _LazyEdge? _keyboardEdge({required bool isEnd, required bool forward}) {
    _origin = _dragging = null;
    if (_start == null || _end == null) _start = _end = forward ? _first : _last;
    return isEnd ? _end : _start;
  }

  void _keyboardMoved(_LazyEdge edge, {required bool isEnd}) {
    if (isEnd) {
      _end = edge;
    } else {
      _start = edge;
    }
    // 移動的那一端留在看得到的地方。
    final item = _items.where((item) => item.widget.index == edge.item).firstOrNull;
    final box = item?.context.findRenderObject();
    if (box == null) return;
    for (final policy in const [
      ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      ScrollPositionAlignmentPolicy.keepVisibleAtStart,
    ]) {
      _position?.ensureVisible(box, alignmentPolicy: policy);
    }
    _schedule();
  }

  /// 照字、詞、段、全文延伸：內容都在資料裡，那一端有沒有建出來都一樣。到一行的開頭、結尾要看折行，照建出來的那一段。
  void _extend(GranularlyExtendSelectionEvent event) {
    final GranularlyExtendSelectionEvent(:forward, :isEnd, :granularity) = event;
    var edge = _keyboardEdge(isEnd: isEnd, forward: forward);
    if (edge == null) return;
    if (granularity == TextGranularity.document) {
      _keyboardMoved(forward ? _last! : _first!, isEnd: isEnd);
      return;
    }
    if (edge.offset == (forward ? _textOf(edge).length : 0)) {
      edge = _beside(edge, forward);
      if (edge == null) return;
    }
    final text = _textOf(edge);
    final int offset;
    if (granularity == TextGranularity.line) {
      final piece = _pieceOf(edge, _pieces());
      if (piece != null) {
        _select(piece, edge, edge);
        piece.selectable.dispatchSelectionEvent(event);
      }
      final range = piece?.selectable.getSelection();
      offset = (isEnd ? range?.endOffset : range?.startOffset) ?? (forward ? text.length : 0);
    } else {
      final painter = granularity == TextGranularity.word
          ? (TextPainter(
              text: TextSpan(text: text),
              textDirection: TextDirection.ltr,
            )..layout())
          : null;
      final boundary =
          painter?.wordBoundaries.moveByWordBoundary ??
          (granularity == TextGranularity.paragraph ? ParagraphBoundary(text) : CharacterBoundary(text));
      offset = forward
          ? boundary.getTrailingTextBoundaryAt(edge.offset) ?? text.length
          : boundary.getLeadingTextBoundaryAt(edge.offset - 1) ?? 0;
      painter?.dispose();
    }
    _keyboardMoved(_LazyEdge(edge.item, edge.part, offset), isEnd: isEnd);
  }

  /// 往上、往下一行：折行的一段先在裡面移動，到頭了換到隔壁那一段。
  void _extendLine(DirectionallyExtendSelectionEvent event) {
    final isEnd = event.isEnd;
    final forward =
        event.direction == SelectionExtendDirection.nextLine || event.direction == SelectionExtendDirection.forward;
    final edge = _keyboardEdge(isEnd: isEnd, forward: forward);
    if (edge == null) return;
    final pieces = _pieces();
    _LazyEdge? moved(_LazyPiece? piece, DirectionallyExtendSelectionEvent event) {
      if (piece == null) return null;
      final result = piece.selectable.dispatchSelectionEvent(event);
      final range = piece.selectable.getSelection();
      if (result != SelectionResult.end || range == null) return null;
      return _LazyEdge(piece.item, piece.part, isEnd ? range.endOffset : range.startOffset);
    }

    final here = _pieceOf(edge, pieces);
    if (here != null) _select(here, edge, edge);
    final inside = moved(here, event);
    if (inside != null) {
      _keyboardMoved(inside, isEnd: isEnd);
      return;
    }
    final beside = _beside(edge, forward);
    if (beside == null) {
      _keyboardMoved(forward ? _last! : _first!, isEnd: isEnd);
      return;
    }
    final next = _pieceOf(beside, pieces);
    if (next != null) _select(next, beside, beside);
    _keyboardMoved(
      moved(
            next,
            event.copyWith(direction: forward ? SelectionExtendDirection.forward : SelectionExtendDirection.backward),
          ) ??
          _LazyEdge(beside.item, beside.part, math.min(edge.offset, _textOf(beside).length)),
      isEnd: isEnd,
    );
  }

  /// 完整的內容，每一段一行。兩端沒有選到任何字的那一段不算一行（例如從上一行的結尾開始拖），跟整份都建出來時的結果一致。
  @override
  SelectedContent? getSelectedContent() {
    final (start, end) = (_start, _end);
    if (start == null || end == null) return null;
    final (low, high) = start.compareTo(end) <= 0 ? (start, end) : (end, start);
    final lines = <String>[];
    for (var item = low.item; item <= high.item; item++) {
      for (final (part, text) in _texts.textsAt(item).indexed) {
        if (item == low.item && part < low.part || item == high.item && part > high.part) continue;
        final from = item == low.item && part == low.part ? low.offset : 0;
        final to = item == high.item && part == high.part ? high.offset : text.length;
        if (from < to) lines.add(text.substring(from, to));
      }
    }
    return lines.isEmpty ? null : SelectedContent(plainText: lines.join('\n'));
  }

  /// [edge] 之前有幾個字（不算行與行之間的換行，跟框架一致）。
  int _lengthBefore(_LazyEdge edge) {
    var length = edge.offset;
    for (var item = 0; item <= edge.item; item++) {
      for (final (part, text) in _texts.textsAt(item).indexed) {
        if (item < edge.item || part < edge.part) length += text.length;
      }
    }
    return length;
  }

  @override
  int get contentLength {
    final last = _last;
    return last == null ? 0 : _lengthBefore(last);
  }

  @override
  SelectedContentRange? getSelection() {
    final (start, end) = (_start, _end);
    if (start == null || end == null) return null;
    return SelectedContentRange(startOffset: _lengthBefore(start), endOffset: _lengthBefore(end));
  }

  // 內容照資料，一開始就選得到；建出來的項目多少都不影響。
  @override
  SelectionGeometry get value => _value;
  var _value = const SelectionGeometry(status: SelectionStatus.none, hasContent: true);

  void _refresh() {
    final pieces = _pieces();
    final next = _measure(pieces);
    if (next != _value) {
      _value = next;
      notifyListeners();
    }
    _placeHandles(pieces);
  }

  SelectionGeometry _measure(List<_LazyPiece> pieces) {
    final (start, end) = (_start, _end);
    if (start == null || end == null || !hasSize) {
      return const SelectionGeometry(status: SelectionStatus.none, hasContent: true);
    }
    final order = start.compareTo(end);
    final area = Offset.zero & containerSize;
    SelectionPoint point(_LazyEdge edge, {required bool isEnd}) {
      final piece = _pieceOf(edge, pieces);
      final value = piece?.selectable.value;
      if ((isEnd ? value?.endSelectionPoint : value?.startSelectionPoint) case final at?) {
        final local = MatrixUtils.transformPoint(getTransformFrom(piece!.selectable), at.localPosition);
        if (local.isFinite) {
          return SelectionPoint(localPosition: local, lineHeight: at.lineHeight, handleType: at.handleType);
        }
      }
      // 還沒建出來的那一端在畫面外：外層的選取區需要一個位置（按住 Shift 點選、選單擺在哪裡），放在畫面外的那一頭。
      final above = pieces.isEmpty || edge.item <= pieces.first.item;
      return SelectionPoint(
        localPosition: Offset(0, above ? -area.height : area.height * 2),
        lineHeight: 16,
        handleType: order == 0
            ? TextSelectionHandleType.collapsed
            : (order < 0) == isEnd
            ? TextSelectionHandleType.right
            : TextSelectionHandleType.left,
      );
    }

    return SelectionGeometry(
      status: order == 0 ? SelectionStatus.collapsed : SelectionStatus.uncollapsed,
      hasContent: true,
      startSelectionPoint: point(start, isEnd: false),
      endSelectionPoint: point(end, isEnd: true),
      selectionRects: [
        for (final piece in pieces)
          if (piece.selectable.value.selectionRects case final rects when rects.isNotEmpty)
            if (getTransformFrom(piece.selectable) case final transform)
              for (final rect in rects)
                if (MatrixUtils.transformRect(transform, rect).intersect(area) case final shown
                    when shown.isFinite && !shown.isEmpty)
                  shown,
      ],
    );
  }

  @override
  void pushHandleLayers(LayerLink? startHandle, LayerLink? endHandle) {
    if (_startHandle == startHandle && _endHandle == endHandle) return;
    _startHandle = startHandle;
    _endHandle = endHandle;
    if (startHandle == null && endHandle == null) {
      // 外層的選取區收掉時也會走到這裡，那時清單已經不在畫面上，不能再量。
      for (final old in {?_startOwner, ?_endOwner}) {
        old.pushHandleLayers(null, null);
      }
      _startOwner = _endOwner = null;
    } else if (_start != null) {
      _placeHandles(_pieces());
    }
  }

  /// 觸控的兩個把手跟著兩端所在的那一段畫；那一端在畫面外時不畫。
  void _placeHandles(List<_LazyPiece> pieces) {
    final area = hasSize ? (Offset.zero & containerSize).inflate(5) : Rect.zero;
    Selectable? owner(LayerLink? handle, _LazyEdge? edge, SelectionPoint? point) =>
        handle != null && point != null && area.contains(point.localPosition)
        ? _pieceOf(edge, pieces)?.selectable
        : null;
    final start = owner(_startHandle, _start, _value.startSelectionPoint);
    final end = owner(_endHandle, _end, _value.endSelectionPoint);
    for (final old in {?_startOwner, ?_endOwner}) {
      if (old != start && old != end) old.pushHandleLayers(null, null);
    }
    _startOwner = start;
    _endOwner = end;
    if (start != null) start.pushHandleLayers(_startHandle, start == end ? _endHandle : null);
    if (end != null && end != start) end.pushHandleLayers(null, _endHandle);
  }

  void _dropped(Selectable selectable) {
    if (_startOwner == selectable) _startOwner = null;
    if (_endOwner == selectable) _endOwner = null;
    _changed();
  }

  // 有字的項目經 LazySelectionItem 登記，不會直接登記到這裡。
  @override
  void add(Selectable selectable) {}

  @override
  void remove(Selectable selectable) {}

  @override
  void dispose() {
    _disposed = true;
    _autoScroller?.stopAutoScroll();
    _position?.removeListener(_changed);
    super.dispose();
  }
}

/// 包住惰性清單：停用 Scrollable 自帶的選取，並把外層選取區的狀態（是否正在拖動）告訴 [delegate]。
class LazySelectionArea extends StatefulWidget {
  const LazySelectionArea({super.key, required this.delegate, required this.child});

  final LazySelectionDelegate delegate;
  final Widget child;

  @override
  State<LazySelectionArea> createState() => _LazySelectionAreaState();
}

class _LazySelectionAreaState extends State<LazySelectionArea> {
  ValueListenable<SelectableRegionSelectionStatus>? _status;

  void _moved() => widget.delegate._status(_status?.value == SelectableRegionSelectionStatus.changing);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final status = SelectableRegionSelectionStatusScope.maybeOf(context);
    if (identical(status, _status)) return;
    _status?.removeListener(_moved);
    _status = status?..addListener(_moved);
  }

  @override
  void dispose() {
    _status?.removeListener(_moved);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: widget.delegate._pointerDown,
    onPointerUp: widget.delegate._pointerEnd,
    onPointerCancel: widget.delegate._pointerEnd,
    child: SelectionContainer(
      delegate: widget.delegate,
      child: SelectionContainer.disabled(child: widget.child),
    ),
  );
}

/// 惰性清單裡有字的一項：把它的字登記到 [delegate]，不必為了選取而留著。
class LazySelectionItem extends StatefulWidget {
  const LazySelectionItem({super.key, required this.delegate, required this.index, required this.child});

  final LazySelectionDelegate delegate;
  final int index;
  final Widget child;

  @override
  State<LazySelectionItem> createState() => _LazySelectionItemState();
}

class _LazySelectionItemState extends State<LazySelectionItem> implements SelectionRegistrar {
  final _selectables = <Selectable>[];

  /// 這一項裡的每一段，由上到下、由左到右。
  List<Selectable> _ordered() {
    if (_selectables.length < 2) return _selectables;
    final box = context.findRenderObject();
    final rects = {
      for (final selectable in _selectables)
        selectable: MatrixUtils.transformRect(
          selectable.getTransformTo(box),
          LazySelectionDelegate._rectOf(selectable),
        ),
    };
    return _selectables.toList()..sort((a, b) {
      final (one, two) = (rects[a]!, rects[b]!);
      if (one.bottom <= two.top + 1) return -1;
      if (two.bottom <= one.top + 1) return 1;
      return one.left.compareTo(two.left);
    });
  }

  @override
  void add(Selectable selectable) {
    _selectables.add(selectable..addListener(widget.delegate._changed));
    widget.delegate._changed();
  }

  @override
  void remove(Selectable selectable) {
    _selectables.remove(selectable..removeListener(widget.delegate._changed));
    widget.delegate._dropped(selectable);
  }

  @override
  void initState() {
    super.initState();
    widget.delegate._items.add(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    widget.delegate._attach(Scrollable.of(context));
  }

  @override
  void dispose() {
    widget.delegate._items.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SelectionRegistrarScope(registrar: this, child: widget.child);
}
