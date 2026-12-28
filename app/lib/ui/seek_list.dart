// 能直接跳到很遠一項的清單（對話縮影拖動時用）。Flutter 的 SliverList 從建出來的那一段一項一項排到要去的位置，上千輪的
// 對話從最新拖到最早要在一格裡排完中間的每一項；這裡先照每一項的高度（量過的、沒量過的用估的）算出那一項的位置，把建出來的
// 那一段整個放掉，從那一項接著排。估的位置跟真的有出入：捲回清單的起點附近時，把整段的位置連同捲動位置一起改成對的
// （畫面上不動），不會撞到起點才跳一下。
//
// 沒有跳過時的排法跟 SliverList 一樣；只多做兩件事：記下每一項排出來的高度，總長照 [SeekExtents] 估（SliverList 是照畫面上
// 那幾項的平均，長短差很多時會忽大忽小）。
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// 每一項多高：量過的照量的，沒量過的照估的。
abstract interface class SeekExtents {
  /// 第 [index] 項之前（靠捲動起點那一側）的每一項加起來多高；[index] 是總數時是全部。
  double before(int index);

  /// 第 [index] 項排出來多高。
  void measured(int index, double extent);
}

/// 跳到某一項（見檔頭）。只決定那一項排在哪裡，捲動位置由呼叫的人接著設（ScrollController.jumpTo）。
class SeekListController {
  RenderSeekSliverList? _render;

  /// 還沒排過的清單第一次從第幾項開始排（null 是從頭），用過就清掉。捲動的起點由呼叫的人照 [SeekExtents.before] 設好。
  int? first;

  /// 下一次排版從第 [index] 項接著排；它已經建出來時不必跳（傳回 false）。
  bool seek(int index) => _render?._seekTo(index) ?? false;
}

class SeekSliverList extends SliverMultiBoxAdaptorWidget {
  const SeekSliverList({super.key, required super.delegate, required this.controller, required this.extents});

  final SeekListController controller;
  final SeekExtents extents;

  @override
  SliverMultiBoxAdaptorElement createElement() => SliverMultiBoxAdaptorElement(this, replaceMovedChildren: true);

  @override
  RenderSeekSliverList createRenderObject(BuildContext context) => RenderSeekSliverList(
    childManager: context as SliverMultiBoxAdaptorElement,
    controller: controller,
    extents: extents,
  );

  @override
  void updateRenderObject(BuildContext context, RenderSeekSliverList renderObject) {
    renderObject
      ..controller = controller
      ..extents = extents;
  }

  @override
  double? estimateMaxScrollOffset(
    SliverConstraints? constraints,
    int firstIndex,
    int lastIndex,
    double leadingScrollOffset,
    double trailingScrollOffset,
  ) {
    final count = delegate.estimatedChildCount;
    if (count == null) return null;
    return trailingScrollOffset + math.max(0, extents.before(count) - extents.before(lastIndex + 1));
  }
}

class RenderSeekSliverList extends RenderSliverList {
  RenderSeekSliverList({required super.childManager, required this._controller, required this.extents});

  SeekListController _controller;
  set controller(SeekListController value) {
    if (identical(_controller, value)) return;
    if (identical(_controller._render, this)) _controller._render = null;
    _controller = value;
    if (attached) value._render = this;
  }

  SeekExtents extents;

  /// 下一次排版要從哪一項接著排、那一項排在哪裡。位置在呼叫的當下就算好：呼叫的人照同一份估的高度設捲動位置，排版前
  /// 重建時估的高度可能又補算過，照新的排就跟捲動位置對不上。
  ({int index, double at})? _seek;

  /// 跳過之後還沒有回到起點：這一段的位置是照估的高度算的。
  var _estimated = false;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controller._render = this;
  }

  @override
  void detach() {
    if (identical(_controller._render, this)) _controller._render = null;
    super.detach();
  }

  bool _seekTo(int index) {
    final first = firstChild;
    final last = lastChild;
    if (first == null || last == null || (index >= indexOf(first) && index <= indexOf(last))) return false;
    _seek = (index: index, at: extents.before(index));
    markNeedsLayout();
    return true;
  }

  @override
  void performLayout() {
    final first = _controller.first;
    final seek = firstChild == null && first != null ? (index: first, at: extents.before(first)) : _seek;
    _seek = _controller.first = null;
    if (seek != null) {
      childManager.didStartLayout();
      if (firstChild != null) collectGarbage(childCount, 0);
      // 建不出那一項（清單剛好變短了）：照原本的做法從頭排。
      _estimated = addInitialChild(index: seek.index, layoutOffset: seek.at);
    }
    final anchor = _estimated ? firstChild : null;
    final at = anchor == null ? 0.0 : childScrollOffset(anchor)!;
    super.performLayout();
    final laid = geometry!;
    if (laid.scrollOffsetCorrection != null) return;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      extents.measured(indexOf(child), paintExtentOf(child));
    }
    if (!_estimated) return;
    _settle();
    // 估得比實際高：排到第一項時 SliverList 把整段移回起點，捲動位置跟著補，畫面不動。已經捲到起點的補不回來。
    final moved = _estimated || anchor?.parent != this ? 0.0 : childScrollOffset(anchor!)! - at;
    if (moved.abs() > 0.5 && constraints.scrollOffset + moved >= 0) {
      geometry = SliverGeometry(scrollOffsetCorrection: moved);
    }
  }

  /// 估的位置接近起點時改成對的：整段一起移，捲動位置跟著補同樣多，畫面不動。
  void _settle() {
    final first = firstChild!;
    final index = indexOf(first);
    final at = childScrollOffset(first)!;
    if (index == 0) {
      _estimated = at.abs() > precisionErrorTolerance;
      if (!_estimated) return;
    }
    final right = index == 0 ? 0.0 : extents.before(index);
    final near = constraints.viewportMainAxisExtent * 2;
    final drift = right - at;
    // 補完不能捲到起點之前（那時照 SliverList 自己的做法修正）。
    if (drift.abs() <= 0.5 || math.min(at, right) > near || constraints.scrollOffset + drift < 0) return;
    for (RenderBox? child = first; child != null; child = childAfter(child)) {
      final data = child.parentData! as SliverMultiBoxAdaptorParentData;
      data.layoutOffset = data.layoutOffset! + drift;
    }
    geometry = SliverGeometry(scrollOffsetCorrection: drift);
  }
}
