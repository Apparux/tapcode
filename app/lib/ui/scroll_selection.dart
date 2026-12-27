// 捲動區的選取：Flutter 3.47 的 Scrollable 選取代理把 local 的捲動距離直接加減到 global 座標，
// 外層有 UiScale 時偏差會隨捲動距離累積。直接登記清單內容，端點以捲動原點的 local 座標保存，
// 再由 RenderBox 轉回 global；自動捲動與新項目加入時的選取仍交給公開的框架元件。
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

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
      _autoScroller?.startAutoScrollIfNecessary(_autoScrollTarget(event.globalPosition, box));
      if (_autoScroller?.scrolling ?? false) return SelectionResult.pending;
    }
    return result;
  }

  /// 以觸點為中心在仍可捲動的方向上擴展 48px 作為自動捲動目標矩形，靠近可視區邊緣 48px 內即可平滑滾屏；
  /// 已貼邊或不可捲動的方向不外擴，避免拖選首尾數行時誤觸發自動捲動。
  Rect _autoScrollTarget(Offset position, RenderBox? box) {
    final pos = _position;
    if (box == null ||
        !box.hasSize ||
        box.size.isEmpty ||
        pos == null ||
        !pos.hasPixels ||
        !pos.hasContentDimensions ||
        pos.maxScrollExtent <= pos.minScrollExtent) {
      return Rect.fromLTWH(position.dx, position.dy, 0, 0);
    }
    final reverse = _scrollable?.axisDirection == AxisDirection.up;
    final canScrollUp = reverse ? pos.pixels < pos.maxScrollExtent - 0.5 : pos.pixels > pos.minScrollExtent + 0.5;
    final canScrollDown = reverse ? pos.pixels > pos.minScrollExtent + 0.5 : pos.pixels < pos.maxScrollExtent - 0.5;
    final visible = MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);
    final margin = math.min(48.0, visible.height / 3);
    final topPad = canScrollUp ? margin : 0.0;
    final bottomPad = canScrollDown ? margin : 0.0;
    return Rect.fromLTRB(position.dx, position.dy - topPad, position.dx, position.dy + bottomPad);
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
