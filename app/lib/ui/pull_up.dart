// CSS 的負的上外距（`margin-top: -6px`）：往上挪 [by]，佔的高度也少 [by]，後面的東西跟著往上（Transform 只挪畫的位置、
// 不扣高度）。「派出去的任务」、定時任務收件箱手機上換到下一行的動作，與每週那幾天的膠囊用它。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

class PullUp extends SingleChildRenderObjectWidget {
  const PullUp({super.key, required this.by, super.child});

  final double by;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderPullUp(by);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) => (renderObject as _RenderPullUp).by = by;
}

class _RenderPullUp extends RenderShiftedBox {
  _RenderPullUp(this._by) : super(null);

  double _by;
  set by(double value) {
    if (value == _by) return;
    _by = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints.loosen(), parentUsesSize: true);
    (child.parentData! as BoxParentData).offset = Offset(0, -_by);
    size = constraints.constrain(Size(child.size.width, math.max(0, child.size.height - _by)));
  }
}
