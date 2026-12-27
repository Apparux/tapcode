// 捲動錨定：照瀏覽器的 scroll anchoring（CSS 的 `overflow-anchor: auto`；Chromium 的
// third_party/blink/renderer/core/layout/scroll_anchor.cc）。捲動區不在最上面時，上面的內容變高、變矮（多了一段、少了一列），
// 看得到的範圍裡最上面那一項留在原處，不被推走。網頁端的會話欄（`.session-nav`）靠瀏覽器做這件事；Flutter 的捲動區照捲動的
// 位置排，上方內容長高時原本可見的項目會被往下推離視窗。
//
// 做法：每一格畫完之後照 Chromium 的 FindAnchorRecursive 找錨點（依序看每個子節點：完整看得到的就是它；只露出一部分的先
// 記下、再往裡面找；看不到的跳過），記下它在內容裡的位置。下一次排完它的位置變了多少，就用 scrollOffsetCorrection 把捲動
// 位置補多少（同一格裡重排，不會閃一下）。
// - 位置照排版算（父節點給的 offset、sliver 的 childScrollOffset），不算 Transform 這類只改畫法的：排版當中只有父節點能讀
//   子節點的大小，找錨點（要讀大小）才放到畫完之後。
// - 捲動位置是 0（在最上面）時不補，跟 Chromium 一樣：上面多了東西，最上面那一項照樣往下移。
// - 補完不捲到最上面以上（scrollTop 不是負的）。
// - 錨點下面的東西變了（錨點跟正在看的那一列之間多了一列）照樣往下推，跟網頁端一樣：錨點是看得到的最上面那一項，不是
//   正在看的那一列。錨點自己被拿掉時不補，下一格換新的錨點。
// - 裡面的清單自己要修正捲動位置時（估的位置不準），這一輪不補、錨點作廢，畫完再重新找；不然兩邊各補一次，畫面反而被推走
//   （網頁端的對話清單就是為了這個關掉瀏覽器的錨定，見 styles.css 的 `.chat-scroll.is-virtual`）。
// - 錨點是 RenderObject：清單的每一項都要有 key，換了位置的項目才會帶著自己的 RenderObject 走（沒有 key 的照索引沿用，
//   錨點會跟錯項目）。
// - 單次固定（[ScrollAnchorController.pin]）：展開／收起步驟或過程前，指定在本次排版把該標題固定於目標頂端（覆蓋自動錨點
//   與 `minScrollOffset` 門檻），同一格內直接由 `scrollOffsetCorrection` 補齊並於畫完清除；展開幅度遠大於快取時以多步跨距逼近，
//   僅適用於 `shrinkWrap: true` 的清單（一般 `RenderViewport` 除錯模式對單一子項限制最多 10 次重排）。若步數仍用盡則退回該格起始
//   捲動位置，不停在半路；目標於改動後消失時不補。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// 捲動錨定的單次固定設定：指定在本次排版將 [tag] 或 [target] 的頂端固定於視口頂端往下 [desiredTop] 處。
class _ScrollAnchorPin {
  _ScrollAnchorPin({this.tag, this.target, required this.desiredTop, this.index});

  /// 透過 [ScrollAnchorBox.tag] 直接於 [ScrollAnchorController] 查詢渲染樹中已附著的 [RenderScrollAnchorBox]（不碰 Element）。
  final Object? tag;

  /// 未設 [tag] 時使用的目標回呼（回傳已附著的 [RenderBox]，不可於排版期觸碰已停用的 Element）。
  final RenderBox? Function()? target;
  final double desiredTop;

  /// 目標項目在內層 `SliverList` 的索引（供展開或收起幅度大於快取範圍、目標暫未掛出時推導補償方向）。
  final int? Function()? index;
}

/// 捲動錨定的單次固定控制（例如展開／收起步驟時，在同一格排版內把被點擊的標題固定在目標位置，避免先畫錯一格再跳回）。
/// 多步跨距逼近依賴 `RenderShrinkWrappingViewport` 無單項重排次數上限的特性，故僅適用於 `shrinkWrap: true` 的清單
/// （一般 `RenderViewport` 在除錯模式中每個子項最多只允許 10 次重排修正）。
class ScrollAnchorController {
  RenderSliverScrollAnchor? _render;
  _ScrollAnchorPin? _pending;
  final _boxes = <Object, RenderScrollAnchorBox>{};

  /// 指定下一次排版（同一格）把 [tag] 對應的 [ScrollAnchorBox]（扣除 [ScrollAnchorBox.topInset] 後的內容頂端）
  /// 固定在捲動區頂端往下 [desiredTop] 處；補完後於該格畫完自動清除，若改動後目標消失則不捲動。
  void pinTag(Object tag, {required double desiredTop, int? Function()? index}) {
    _pending = _ScrollAnchorPin(tag: tag, desiredTop: desiredTop, index: index);
    _render?._setPin(_pending);
  }

  /// 指定下一次排版（同一格）把 [target] 的頂端固定在捲動區頂端往下 [desiredTop] 處（捲動區自身座標）。
  /// 補完後於該格畫完自動清除；若這次改動後目標消失，則不捲動。
  void pin({required RenderBox? Function() target, required double desiredTop, int? Function()? index}) {
    _pending = _ScrollAnchorPin(target: target, desiredTop: desiredTop, index: index);
    _render?._setPin(_pending);
  }

  /// 取消尚未消耗的單次固定。
  void clear() {
    _pending = null;
    _render?._setPin(null);
  }

  /// 建出來的每一項（有 tag 的）這時在捲動區裡的上下緣：上緣扣掉 [ScrollAnchorBox.topInset]。清單排完就能問（外層的版面在
  /// 同一格裡照它排，不必等畫完），不碰子孫的 `size`。只給 `shrinkWrap: true` 的反轉清單用。
  Map<Object, ({double top, double bottom})> spans() => _render?._spans(_boxes) ?? const {};

  RenderScrollAnchorBox? _boxOf(Object tag) {
    final box = _boxes[tag];
    return box != null && box.attached ? box : null;
  }

  void _register(Object tag, RenderScrollAnchorBox box) => _boxes[tag] = box;

  void _unregister(Object tag, RenderScrollAnchorBox box) {
    if (identical(_boxes[tag], box)) _boxes.remove(tag);
  }

  void _attach(RenderSliverScrollAnchor render) {
    _render = render;
    if (_pending != null) render._setPin(_pending);
  }

  void _detach(RenderSliverScrollAnchor render) {
    if (identical(_render, render)) _render = null;
  }
}

/// 包在倒排清單每一項最外層的代理方框：自身排版完記下高度並於渲染樹附著／卸載時向 [controller] 登記，
/// 讓上層 [RenderSliverScrollAnchor] 在同一格排版期直接計算目標頂端，不觸碰除錯模式禁止的跨層 `size` 或已停用 Element。
class ScrollAnchorBox extends SingleChildRenderObjectWidget {
  const ScrollAnchorBox({super.key, this.controller, this.tag, this.topInset = 0, super.child});

  final ScrollAnchorController? controller;
  final Object? tag;

  /// 項目實際內容頂端相對於此方框頂端的向下偏移（正值為上方 `Padding`，負值為 `PullUp` 向上疊入量）。
  final double topInset;

  @override
  RenderScrollAnchorBox createRenderObject(BuildContext context) =>
      RenderScrollAnchorBox(controller: controller, tag: tag, topInset: topInset);

  @override
  void updateRenderObject(BuildContext context, RenderScrollAnchorBox renderObject) {
    renderObject
      ..setRegistration(controller, tag)
      ..topInset = topInset;
  }
}

class RenderScrollAnchorBox extends RenderProxyBox {
  RenderScrollAnchorBox({this._controller, this._tag, this.topInset = 0});

  ScrollAnchorController? _controller;
  Object? _tag;
  double topInset;
  double _extent = 0;

  /// 最近一次排版完的自身高度（供 [RenderSliverScrollAnchor] 在排版期安全讀取）。
  double get extent => _extent;

  void setRegistration(ScrollAnchorController? controller, Object? tag) {
    if (identical(_controller, controller) && _tag == tag) return;
    if (attached && _tag != null) _controller?._unregister(_tag!, this);
    _controller = controller;
    _tag = tag;
    if (attached && _tag != null) _controller?._register(_tag!, this);
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    if (_tag != null) _controller?._register(_tag!, this);
  }

  @override
  void detach() {
    if (_tag != null) _controller?._unregister(_tag!, this);
    super.detach();
  }

  @override
  void performLayout() {
    super.performLayout();
    _extent = hasSize ? size.height : 0;
  }
}

/// 包住捲動區裡的 sliver（例如 `SliverPadding` 加 `SliverList`），照瀏覽器的捲動錨定排（見檔案開頭）。要放在捲動區的第一個
/// sliver（內容與可視範圍都從它的頂端算），同時支援往下捲（`AxisDirection.down`）與反轉對話清單（`AxisDirection.up`）。
class SliverScrollAnchor extends SingleChildRenderObjectWidget {
  const SliverScrollAnchor({
    super.key,
    required Widget sliver,
    this.minScrollOffset,
    this.controller,
    this.onCorrected,
    this.keepTop = false,
  }) : super(child: sliver);

  /// 超過此捲動距離才啟用錨定；省略時 `AxisDirection.down` 為 0、`AxisDirection.up` 為 48（避免停在底端附近時擋住貼底跟隨）。
  final double? minScrollOffset;

  /// 單次固定控制：指定某項在本次排版固定於目標位置（覆蓋自動錨點與 [minScrollOffset] 門檻）。
  final ScrollAnchorController? controller;

  /// 同一格排版中以 `scrollOffsetCorrection` 校正捲動位置後，於該格畫完回呼（`correctBy` 不會通知 `ScrollController` 監聽器）。
  final VoidCallback? onCorrected;

  /// 反轉清單預設留住看得到的最下面一項（新內容都接在最下面）。新內容會插在看得到的範圍中間時（團隊動態：進行中與待處理
  /// 固定在最下面，新的一則插在它們上面）改留最上面一項，正在讀的上半段才不會被推走。
  final bool keepTop;

  @override
  RenderSliverScrollAnchor createRenderObject(BuildContext context) => RenderSliverScrollAnchor(
    minScrollOffset: minScrollOffset,
    controller: controller,
    onCorrected: onCorrected,
    keepTop: keepTop,
  );

  @override
  void updateRenderObject(BuildContext context, RenderSliverScrollAnchor renderObject) {
    renderObject
      ..minScrollOffset = minScrollOffset
      ..controller = controller
      ..onCorrected = onCorrected
      ..keepTop = keepTop;
  }
}

class RenderSliverScrollAnchor extends RenderProxySliver {
  RenderSliverScrollAnchor({this._minScrollOffset, this._controller, this.onCorrected, this.keepTop = false});

  double? _minScrollOffset;
  set minScrollOffset(double? value) {
    if (_minScrollOffset == value) return;
    _minScrollOffset = value;
  }

  ScrollAnchorController? _controller;
  set controller(ScrollAnchorController? value) {
    if (identical(_controller, value)) return;
    if (attached) _controller?._detach(this);
    _controller = value;
    if (attached) _controller?._attach(this);
  }

  VoidCallback? onCorrected;

  /// 見 [SliverScrollAnchor.keepTop]；畫完重找錨點時生效。
  bool keepTop;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controller?._attach(this);
  }

  @override
  void detach() {
    _controller?._detach(this);
    super.detach();
  }

  RenderBox? _anchor;

  /// 錨點的前緣在內容裡的位置（往下捲是上緣、反轉清單是下緣；不跟著捲動變）。
  double _anchorAt = 0;

  /// 本格單次固定設定（於該格畫完清除，覆蓋自動錨點與捲動門檻）。
  _ScrollAnchorPin? _pin;
  int _pinGen = 0;
  int _pinSteps = 0;
  double? _pinStartScroll;
  var _correctedThisFrame = false;

  void _setPin(_ScrollAnchorPin? pin) {
    _pin = pin;
    _pinSteps = 0;
    _pinStartScroll = null;
    _pinGen++;
    if (pin != null) {
      _anchor = null;
      final gen = _pinGen;
      // 無論本次是否觸發重排，該格畫完即自動清除，避免單次固定外洩到之後的使用者捲動。
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (_pinGen == gen) {
          _pin = null;
          _pinSteps = 0;
          _pinStartScroll = null;
          if (_controller != null && identical(_controller!._render, this)) {
            _controller!._pending = null;
          }
        }
      }, debugLabel: 'SliverScrollAnchor.clearPin');
      if (attached) markNeedsLayout();
    }
  }

  /// 找錨點時暫存的候選（只露出一部分的）。
  RenderBox? _candidate;

  /// [keepTop]：這一次已經找到完整看得到的。
  var _wholeFound = false;

  /// 已經排了「畫完之後找錨點」（一格只排一次）。
  var _queued = false;

  /// 現在的錨點（測試用）。
  @visibleForTesting
  RenderBox? get anchor => _anchor;

  bool get _downward =>
      constraints.axisDirection == AxisDirection.down && constraints.growthDirection == GrowthDirection.forward;

  bool get _upward =>
      constraints.axisDirection == AxisDirection.up && constraints.growthDirection == GrowthDirection.forward;

  bool get _supported => _downward || _upward;

  double get _threshold => _minScrollOffset ?? (_upward ? _reverseThreshold : 0.0);

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      _anchor = null;
      geometry = SliverGeometry.zero;
      return;
    }
    child.layout(constraints, parentUsesSize: true);
    final laid = child.geometry!;
    // 裡面自己要修正（估的位置不準，內容的座標重新起算）：這一輪不補、保留單次固定待同一格下次重排繼續，畫完再重找自動錨點。
    if (laid.scrollOffsetCorrection != null) {
      _anchor = null;
      geometry = laid;
      return;
    }
    final scrolled = constraints.scrollOffset;
    final pin = _pin;
    if (pin != null && _supported) {
      _anchor = null;
      _pinStartScroll ??= scrolled;
      final shift = _pinShift(pin, laid, scrolled);
      if (shift != null && shift.abs() > _slack) {
        if (_pinSteps < _maxPinSteps) {
          _pinSteps++;
          _correctedThisFrame = true;
          geometry = SliverGeometry(scrollOffsetCorrection: shift);
          return;
        }
        // 步數用盡仍未抵達目標：退回這一格開始時的捲動位置再放棄，不可停在半路。
        final start = _pinStartScroll!;
        final content = laid.scrollExtent;
        final maxScroll = content.isFinite
            ? math.max(0.0, content - constraints.viewportMainAxisExtent)
            : double.infinity;
        final restore = maxScroll.isFinite ? start.clamp(0.0, maxScroll) : math.max(0.0, start);
        _pin = null;
        _pinSteps = 0;
        _pinStartScroll = null;
        if (_controller != null && identical(_controller!._render, this)) {
          _controller!._pending = null;
        }
        final rollback = restore - scrolled;
        if (rollback.abs() > _slack) {
          _correctedThisFrame = true;
          geometry = SliverGeometry(scrollOffsetCorrection: rollback);
          return;
        }
      }
      geometry = laid;
      _pickLater();
      return;
    }
    if (!_supported || scrolled <= _threshold) {
      _anchor = null;
      geometry = laid;
      _pickLater();
      return;
    }
    final anchor = _anchor;
    if (anchor != null) {
      final at = _offsetOf(anchor);
      if (at != null) {
        // 錨點在內容裡移了多少，捲動位置就補多少；補完不捲到起點之前（scrollOffset 不為負）。
        final shift = math.max(at - _anchorAt, -scrolled);
        if (shift.abs() > _slack) {
          _anchorAt = at;
          _correctedThisFrame = true;
          geometry = SliverGeometry(scrollOffsetCorrection: shift);
          return;
        }
      }
    }
    geometry = laid;
    _pickLater();
  }

  /// 計算單次固定所需的 `scrollOffsetCorrection`；目標已消失或無需移動時回傳 null。
  double? _pinShift(_ScrollAnchorPin pin, SliverGeometry laid, double scrolled) {
    final viewport = constraints.viewportMainAxisExtent;
    final content = laid.scrollExtent;
    final maxScroll = content.isFinite ? math.max(0.0, content - viewport) : double.infinity;

    final RenderBox? box = pin.tag != null ? _controller?._boxOf(pin.tag!) : pin.target?.call();
    if (box != null) {
      final top = _topOffsetOf(box, useTopInset: pin.tag != null);
      if (top != null) {
        final effectiveViewport = content.isFinite ? math.min(viewport, content) : viewport;
        final currentTop = _upward ? effectiveViewport - top + scrolled : top - scrolled;
        final rawTarget = _upward ? scrolled + (pin.desiredTop - currentTop) : scrolled + (currentTop - pin.desiredTop);
        final clamped = maxScroll.isFinite ? rawTarget.clamp(0.0, maxScroll) : math.max(0.0, rawTarget);
        return clamped - scrolled;
      }
    }

    // 目標本次尚未掛在可見範圍內：先檢查目標索引是否仍在清單中（標題若在這次改動後消失，則完全不補）。
    final targetIndex = pin.index?.call();
    if (targetIndex == null) return null;

    // 1. 若收起後內容變短使目前捲動位置超過新的 maxScroll，先在同一格拉回範圍內，避免 iOS 回彈動畫並讓目標重新掛出。
    if (maxScroll.isFinite && scrolled > maxScroll + _slack) {
      return maxScroll - scrolled;
    }

    // 2. 展開或收起幅度大於快取範圍致目標暫未掛出：對照內層 SliverList 已排出的索引範圍，同一格跨步逼近目標再精準對齊。
    final adaptor = _findAdaptor(child);
    final first = adaptor?.firstChild;
    final last = adaptor?.lastChild;
    if (first == null || last == null) return null;
    final firstIndex = (first.parentData as SliverMultiBoxAdaptorParentData?)?.index;
    final lastIndex = (last.parentData as SliverMultiBoxAdaptorParentData?)?.index;
    if (firstIndex == null || lastIndex == null) return null;
    if (targetIndex > lastIndex) {
      final next = maxScroll.isFinite ? math.min(maxScroll, scrolled + viewport) : scrolled + viewport;
      return next - scrolled;
    }
    if (targetIndex < firstIndex) {
      final next = math.max(0.0, scrolled - viewport);
      return next - scrolled;
    }
    return null;
  }

  Map<Object, ({double top, double bottom})> _spans(Map<Object, RenderScrollAnchorBox> boxes) {
    final laid = geometry;
    if (laid == null || laid.scrollOffsetCorrection != null || !_upward) return const {};
    // 捲動區只有內容那麼高（shrinkWrap），內容比畫面長時是畫面那麼高。
    final view = math.min(constraints.viewportMainAxisExtent, laid.scrollExtent) + constraints.scrollOffset;
    final out = <Object, ({double top, double bottom})>{};
    for (final MapEntry(key: tag, value: box) in boxes.entries) {
      final at = _topOffsetOf(box);
      if (at == null) continue;
      final top = view - at;
      out[tag] = (top: top + box.topInset, bottom: top + box.extent);
    }
    return out;
  }

  static RenderSliverMultiBoxAdaptor? _findAdaptor(RenderObject? node) {
    while (node != null) {
      if (node is RenderSliverMultiBoxAdaptor) return node;
      if (node is RenderObjectWithChildMixin<RenderSliver>) {
        node = node.child;
      } else {
        return null;
      }
    }
    return null;
  }

  /// [box] 頂端在內容裡的位置（向下捲動自頂端起算、反轉清單自底端往上起算）；不在可見繪製樹內時回傳 null。
  /// 反轉清單透過外層 [RenderScrollAnchorBox.extent] 取得項目高度，不在排版期觸碰子孫 `size`。
  double? _topOffsetOf(RenderBox box, {bool useTopInset = false}) {
    if (!box.attached) return null;
    if (_downward) {
      final offset = _offsetOf(box);
      if (offset == null) return null;
      return useTopInset && box is RenderScrollAnchorBox ? offset + box.topInset : offset;
    }
    var dy = useTopInset && box is RenderScrollAnchorBox ? box.topInset : 0.0;
    RenderObject node = box;
    while (node is! RenderScrollAnchorBox) {
      if (identical(node, this)) return null;
      final parent = node.parent;
      if (parent == null || !parent.paintsChild(node)) return null;
      final data = node.parentData;
      if (data is BoxParentData) {
        dy += data.offset.dy;
      } else if (data.runtimeType != ParentData) {
        return null;
      }
      node = parent;
    }
    final extent = node.extent;
    var bottom = 0.0;
    while (!identical(node, this)) {
      final parent = node.parent;
      if (parent == null || !parent.paintsChild(node)) return null;
      final offset = _childOffset(parent, node, upward: true);
      if (offset == null) return null;
      bottom += offset;
      node = parent;
    }
    return bottom + extent - dy;
  }

  /// 這一格畫完之後找錨點（排版當中不能讀子孫的大小），並通知呼叫端同步依賴 `ScrollPosition.pixels` 的浮動狀態。
  void _pickLater() {
    if (_queued) return;
    _queued = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      final corrected = _correctedThisFrame;
      _correctedThisFrame = false;
      if (attached && child != null) _pick();
      if (corrected) onCorrected?.call();
    }, debugLabel: 'SliverScrollAnchor.pick');
  }

  /// [box] 的前緣在內容裡的位置（只沿排版偏移與 sliver 的 childScrollOffset 累加，不在排版期讀子孫大小）；
  /// 已經拿掉、不在這裡面、或沒畫出來（清單留著備用的項目）時是 null。
  double? _offsetOf(RenderBox box) {
    if (!box.attached || !box.hasSize) return null;
    final upward = _upward;
    var at = 0.0;
    RenderObject node = box;
    while (!identical(node, this)) {
      final parent = node.parent;
      if (parent == null || !parent.paintsChild(node)) return null;
      final offset = _childOffset(parent, node, upward: upward);
      if (offset == null) return null;
      at += offset;
      node = parent;
    }
    return at;
  }

  /// [child] 的前緣離 [parent] 的前緣多遠（排版的位置）；不知道時是 null。
  /// 反轉清單（`AxisDirection.up`）中 RenderBox 內部座標往下遞增、與捲動方向相反，故只沿 Sliver 與零偏移代理層累加，不讀取子孫尺寸。
  static double? _childOffset(RenderObject parent, RenderObject child, {required bool upward}) {
    if (parent is RenderSliver) return parent.childScrollOffset(child);
    final data = child.parentData;
    if (!upward && data is BoxParentData) return data.offset.dy;
    // 代理類的方框（Semantics、RepaintBoundary、MouseRegion…）給子節點的是沒有位置的 ParentData：跟自己同一個原點。
    return parent is RenderBox && data.runtimeType == ParentData ? 0 : null;
  }

  /// 照 Chromium 的 FindAnchorRecursive 找錨點：看得到的範圍是捲動區的可視範圍（這個 sliver 是第一個，換成內容裡的位置就是
  /// 捲動位置往捲動方向一個可視範圍高）。
  void _pick() {
    _anchor = null;
    if (!_supported || constraints.scrollOffset <= _threshold) return;
    final top = constraints.scrollOffset;
    _candidate = null;
    _wholeFound = false;
    _find(child!, 0, top, top + constraints.remainingPaintExtent, upward: _upward);
    final found = _candidate;
    _candidate = null;
    if (found == null) return;
    final at = _offsetOf(found);
    if (at == null) return;
    _anchor = found;
    _anchorAt = at;
  }

  /// 依序看 [node]（前緣在內容裡的 [at]）與它的子節點：不佔空間或整個看不到的跳過；露出來的記成候選、再往裡面找；完整看得
  /// 到的就是錨點（傳回 true，不再找）。反轉清單（[upward]）止於 Sliver 直接子項（RenderBox），不進入方框內部。
  bool _find(RenderObject node, double at, double top, double bottom, {required bool upward}) {
    if (node is RenderBox) {
      if (!node.hasSize) return false;
      final size = node.size;
      final end = at + size.height;
      if (size.width <= 0 || size.height <= 0 || end <= top || at >= bottom) return false;
      final whole = at >= top - _slack && end <= bottom + _slack;
      if (upward && keepTop) {
        // 由下往上看完全部：最後一個完整看得到的就是最上面那一項；一個都沒有時用露出一部分的。
        if (whole || !_wholeFound) _candidate = node;
        _wholeFound |= whole;
        return false;
      }
      _candidate = node;
      if (whole) return true;
      if (upward) return false;
    }
    var found = false;
    node.visitChildren((child) {
      // 只看自己的子節點裡畫出來的（清單留著備用的項目、Offstage 裡的不算；浮出層的內容不是這裡的子節點）。
      if (found || !identical(child.parent, node) || !node.paintsChild(child)) return;
      final offset = _childOffset(node, child, upward: upward);
      if (offset != null) found = _find(child, at + offset, top, bottom, upward: upward);
    });
    return found;
  }

  /// 反轉清單（`reverse: true`）離底端超過此距離才啟用錨定，避免正在貼底看串流輸出時誤鎖。
  static const _reverseThreshold = 48.0;

  /// 單格內單次固定允許的最大重排補償次數（足以涵蓋數十個畫面高的長回合，且清單逐項排出不重複量測）。
  /// 僅適用於 `shrinkWrap: true` 的捲動區；若仍用盡則退回該格起始位置再放棄。
  static const _maxPinSteps = 64;

  /// 浮點數的誤差：位置差不到這麼多不算移動、邊緣超出不到這麼多算完整看得到。
  static const _slack = 0.01;
}
