// 照網頁端的行高佔高度的一段字：Flutter 排字時把每一行的高取整數（11.6071px、行高 1.6 的一行網頁端是 18.57，Flutter 是 19），
// 幾段、幾行疊下來就比網頁端低（設定的字體選擇頁，一張卡多 1.6）。包在這一層裡的字照原樣畫，佔的高改成「行數 × 網頁端的
// 行高」（行數照畫出來的高換算）；最後一行多出的不到 1 不裁掉。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

class CssLines extends SingleChildRenderObjectWidget {
  const CssLines({super.key, required this.lineHeight, required super.child});

  /// 網頁端一行的高（字級 × line-height，可以有小數）。
  final double lineHeight;

  @override
  RenderCssLines createRenderObject(BuildContext context) => RenderCssLines(lineHeight);

  @override
  void updateRenderObject(BuildContext context, RenderCssLines renderObject) => renderObject.lineHeight = lineHeight;
}

class RenderCssLines extends RenderProxyBox {
  RenderCssLines(this._lineHeight);

  double _lineHeight;
  set lineHeight(double value) {
    if (value == _lineHeight) return;
    _lineHeight = value;
    markNeedsLayout();
  }

  /// 畫出來的高換成網頁端的高：幾行乘網頁端的行高。
  double _snap(double height) => height <= 0 ? 0 : math.max(1, (height / _lineHeight).round()) * _lineHeight;

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints, parentUsesSize: true);
    size = constraints.constrain(Size(child.size.width, _snap(child.size.height)));
  }

  @override
  Size computeDryLayout(covariant BoxConstraints constraints) {
    final child = this.child;
    if (child == null) return constraints.smallest;
    final size = child.getDryLayout(constraints);
    return constraints.constrain(Size(size.width, _snap(size.height)));
  }

  @override
  double computeMinIntrinsicHeight(double width) => _snap(super.computeMinIntrinsicHeight(width));

  @override
  double computeMaxIntrinsicHeight(double width) => _snap(super.computeMaxIntrinsicHeight(width));
}
