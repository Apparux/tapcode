// CSS 的 `display: flex; flex-wrap: wrap; align-items: center`：一個接一個排，放不下就換到下一行；每一行剩下的寬照各項的
// `flex-grow` 分（[FlexItem.grow]），沒有要長大的項時交給 `margin-left: auto` 的那一項（[FlexItem.pushRight]：它與後面的
// 推到最右），或照 `justify-content: space-between` 平均放進項與項之間。換行前每一項的寬是 `flex-basis`（[FlexItem.basis]），
// 沒寫時照它自己的寬（max-content）。Flutter 的 Wrap 不會讓項長大，Row 不會換行，所以另外排。
// 用在設定的日志頁上面那一排（搜尋欄 `flex: 1 1 180px`、來源、只看警告與错误、靠右的「复制」）與主題頁的「深浅」。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// 一行一行排的容器；子元件用 [FlexItem] 包起來才有 basis、grow、pushRight，沒包的照自己的寬、不長大。
class FlexWrap extends MultiChildRenderObjectWidget {
  const FlexWrap({
    super.key,
    this.spacing = 0,
    this.runSpacing = 0,
    this.spaceBetween = false,
    required super.children,
  });

  /// 同一行裡項與項之間（`column-gap`）、行與行之間（`row-gap`）。
  final double spacing;
  final double runSpacing;

  /// `justify-content: space-between`：一行有兩項以上、沒有要長大的項時，剩下的寬平均放進項與項之間。
  final bool spaceBetween;

  @override
  RenderFlexWrap createRenderObject(BuildContext context) => RenderFlexWrap(spacing, runSpacing, spaceBetween);

  @override
  void updateRenderObject(BuildContext context, RenderFlexWrap renderObject) {
    renderObject
      ..spacing = spacing
      ..runSpacing = runSpacing
      ..spaceBetween = spaceBetween;
  }
}

/// 一項的 `flex`：[basis] 是換行前算的寬（null 照自己的寬）；[grow] 大於 0 的分這一行剩下的寬；[pushRight] 是
/// `margin-left: auto`（這一行沒有要長大的項時，它與後面的靠右）。
class FlexItem extends ParentDataWidget<FlexWrapParentData> {
  const FlexItem({super.key, this.basis, this.grow = 0, this.pushRight = false, required super.child});

  final double? basis;
  final double grow;
  final bool pushRight;

  @override
  void applyParentData(RenderObject renderObject) {
    final data = renderObject.parentData! as FlexWrapParentData;
    if (data.basis == basis && data.grow == grow && data.pushRight == pushRight) return;
    data
      ..basis = basis
      ..grow = grow
      ..pushRight = pushRight;
    renderObject.parent?.markNeedsLayout();
  }

  @override
  Type get debugTypicalAncestorWidgetClass => FlexWrap;
}

class FlexWrapParentData extends ContainerBoxParentData<RenderBox> {
  double? basis;
  double grow = 0;
  bool pushRight = false;
}

class RenderFlexWrap extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, FlexWrapParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, FlexWrapParentData> {
  RenderFlexWrap(this._spacing, this._runSpacing, this._spaceBetween);

  double _spacing;
  set spacing(double value) {
    if (value == _spacing) return;
    _spacing = value;
    markNeedsLayout();
  }

  double _runSpacing;
  set runSpacing(double value) {
    if (value == _runSpacing) return;
    _runSpacing = value;
    markNeedsLayout();
  }

  bool _spaceBetween;
  set spaceBetween(bool value) {
    if (value == _spaceBetween) return;
    _spaceBetween = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! FlexWrapParentData) child.parentData = FlexWrapParentData();
  }

  List<RenderBox> get _children {
    final list = <RenderBox>[];
    for (var child = firstChild; child != null; child = childAfter(child)) {
      list.add(child);
    }
    return list;
  }

  static FlexWrapParentData _data(RenderBox child) => child.parentData! as FlexWrapParentData;

  @override
  double computeMinIntrinsicWidth(double height) =>
      _children.fold(0, (widest, child) => math.max(widest, child.getMinIntrinsicWidth(double.infinity)));

  @override
  double computeMaxIntrinsicWidth(double height) {
    final children = _children;
    var total = 0.0;
    for (final child in children) {
      total += _data(child).basis ?? child.getMaxIntrinsicWidth(double.infinity);
    }
    return total + _spacing * math.max(0, children.length - 1);
  }

  @override
  double computeMinIntrinsicHeight(double width) => _arrange(BoxConstraints(maxWidth: width), dry: true).size.height;

  @override
  double computeMaxIntrinsicHeight(double width) => computeMinIntrinsicHeight(width);

  @override
  Size computeDryLayout(covariant BoxConstraints constraints) => _arrange(constraints, dry: true).size;

  @override
  void performLayout() {
    final arranged = _arrange(constraints, dry: false);
    size = arranged.size;
    for (final (index, child) in _children.indexed) {
      _data(child).offset = arranged.offsets[index];
    }
  }

  /// 排好每一項：先照 basis（或自己的寬）分行，再把每一行剩下的寬分給要長大的項，或給靠右的那一項、項與項之間。
  ({Size size, List<Offset> offsets}) _arrange(BoxConstraints constraints, {required bool dry}) {
    final width = constraints.maxWidth;
    final children = _children;
    // 換行前的寬（flex-basis；沒寫的照自己的寬，不超過一整行）。
    final bases = [
      for (final child in children)
        math.min(
          width,
          _data(child).basis ??
              (width.isFinite
                  ? child.getDryLayout(BoxConstraints(maxWidth: width)).width
                  : child.getMaxIntrinsicWidth(double.infinity)),
        ),
    ];
    final lines = <List<int>>[];
    var used = 0.0;
    for (var index = 0; index < children.length; index++) {
      if (lines.isEmpty || (lines.last.isNotEmpty && used + _spacing + bases[index] > width + 0.01)) {
        lines.add([index]);
        used = bases[index];
      } else {
        lines.last.add(index);
        used += _spacing + bases[index];
      }
    }
    final offsets = List<Offset>.filled(children.length, Offset.zero);
    var top = 0.0;
    var right = 0.0;
    for (final (row, line) in lines.indexed) {
      final free = width.isFinite
          ? width - line.fold<double>(0, (sum, index) => sum + bases[index]) - _spacing * (line.length - 1)
          : 0.0;
      final grow = line.fold<double>(0, (sum, index) => sum + _data(children[index]).grow);
      // 每一項最後的寬：剩下的寬照 grow 分；放不下（剩下的是負的）時只縮有 basis 的項（`min-width: 0` 的搜尋欄）。
      final widths = [for (final index in line) bases[index]];
      if (free > 0 && grow > 0) {
        for (final (slot, index) in line.indexed) {
          widths[slot] += free * _data(children[index]).grow / grow;
        }
      } else if (free < 0) {
        final shrinkable = [
          for (final (slot, index) in line.indexed)
            if (_data(children[index]).basis != null) slot,
        ];
        final total = shrinkable.fold<double>(0, (sum, slot) => sum + widths[slot]);
        if (total > 0) {
          for (final slot in shrinkable) {
            widths[slot] = math.max(0, widths[slot] + free * widths[slot] / total);
          }
        }
      }
      final sizes = <Size>[];
      for (final (slot, index) in line.indexed) {
        final child = children[index];
        final fixed = _data(child).basis != null || _data(child).grow > 0;
        final box = fixed
            ? BoxConstraints.tightFor(width: widths[slot])
            : BoxConstraints(maxWidth: math.max(0, widths[slot]));
        if (dry) {
          sizes.add(child.getDryLayout(box));
        } else {
          child.layout(box, parentUsesSize: true);
          sizes.add(child.size);
        }
      }
      final height = sizes.fold<double>(0, (tallest, size) => math.max(tallest, size.height));
      // 沒有要長大的項時，剩下的寬給靠右的那一項（margin-left: auto），或平均放進項與項之間（space-between）。
      final rest = width.isFinite
          ? width - sizes.fold<double>(0, (sum, size) => sum + size.width) - _spacing * (line.length - 1)
          : 0.0;
      final push = line.indexWhere((index) => _data(children[index]).pushRight);
      final between = _spaceBetween && grow == 0 && push < 0 && line.length > 1 && rest > 0
          ? rest / (line.length - 1)
          : 0.0;
      var left = 0.0;
      for (final (slot, index) in line.indexed) {
        if (slot == push && grow == 0 && rest > 0) left += rest;
        offsets[index] = Offset(left, top + (height - sizes[slot].height) / 2);
        left += sizes[slot].width + _spacing + between;
      }
      right = math.max(right, left - _spacing - between);
      top += height + (row < lines.length - 1 ? _runSpacing : 0);
    }
    return (size: constraints.constrain(Size(width.isFinite ? width : right, top)), offsets: offsets);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);
}
