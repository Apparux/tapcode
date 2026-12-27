// 讓一塊東西往左右各多伸出一段，版面仍照原來的寬度排（CSS 的負外距）。對話頁的泡泡、步驟、代碼與批准卡都有底色：往外伸出
// 的正好是它們自己的內距，裡面的字才會跟正文在同一條左緣上。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'form.dart' show cssPx;
import 'ui_scale.dart';

/// 對話頁有底色的那幾塊往外伸多少（電腦 16、手機 12，跟它們自己的左右內距一樣）。
double chatOutset(BuildContext context) => UiScale.mobileOf(context) ? 12 : 16 * cssPx(context);

class Outset extends SingleChildRenderObjectWidget {
  const Outset({super.key, this.left = 0, this.right = 0, required super.child});

  const Outset.sides(double by, {super.key, required super.child}) : left = by, right = by;

  final double left;
  final double right;

  @override
  RenderOutset createRenderObject(BuildContext context) => RenderOutset(left, right);

  @override
  void updateRenderObject(BuildContext context, RenderOutset renderObject) => renderObject
    ..left = left
    ..right = right;
}

class RenderOutset extends RenderShiftedBox {
  RenderOutset(this._left, this._right) : super(null);

  double _left;
  set left(double value) {
    if (value == _left) return;
    _left = value;
    markNeedsLayout();
  }

  double _right;
  set right(double value) {
    if (value == _right) return;
    _right = value;
    markNeedsLayout();
  }

  double get _both => _left + _right;

  BoxConstraints _inner(BoxConstraints box) => box.copyWith(
    minWidth: box.hasTightWidth || box.minWidth > 0 ? box.minWidth + _both : 0,
    maxWidth: box.maxWidth + _both,
  );

  Size _outer(BoxConstraints box, Size child) => box.constrain(Size(math.max(0, child.width - _both), child.height));

  @override
  double computeMinIntrinsicWidth(double height) => math.max(0, (child?.getMinIntrinsicWidth(height) ?? 0) - _both);

  @override
  double computeMaxIntrinsicWidth(double height) => math.max(0, (child?.getMaxIntrinsicWidth(height) ?? 0) - _both);

  @override
  double computeMinIntrinsicHeight(double width) => child?.getMinIntrinsicHeight(width + _both) ?? 0;

  @override
  double computeMaxIntrinsicHeight(double width) => child?.getMaxIntrinsicHeight(width + _both) ?? 0;

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final child = this.child;
    return child == null ? constraints.smallest : _outer(constraints, child.getDryLayout(_inner(constraints)));
  }

  @override
  double? computeDryBaseline(BoxConstraints constraints, TextBaseline baseline) =>
      child?.getDryBaseline(_inner(constraints), baseline);

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(_inner(constraints), parentUsesSize: true);
    size = _outer(constraints, child.size);
    (child.parentData! as BoxParentData).offset = Offset(-_left, 0);
  }

  /// 伸出去的那一段也點得到（外層照自己的大小先擋掉時就到不了這裡，所以重要的按鈕仍放在正文的寬度內）。
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (position.dy < 0 || position.dy >= size.height) return false;
    if (position.dx < -_left || position.dx >= size.width + _right) return false;
    if (!hitTestChildren(result, position: position)) return false;
    result.add(BoxHitTestEntry(this, position));
    return true;
  }
}
