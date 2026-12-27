// 一輪做完的那一行（「改了 2 个文件　+59 −161　测试 24 项通过　$0.21　查看改动」）用到的零件：測試結論的寫法、行內的文字按鈕、
// 把最後一組推到右緣的排版。資料來自 logic/turn_result.dart 的 roundOutcome（跟交付卡同一套：照測試命令分套，有一套沒過就是
// 未通過）；整行在 conversation.dart 的 _TurnFooter 組起來。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../logic/turn_result.dart';
import '../../theme/theme.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/key_focus.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/title_tip.dart';
import '../../ui/ui_scale.dart';

/// 測試那一段怎麼寫：只有一套時寫項數，好幾套時寫套數；沒有跑測試時照實寫。
String outcomeTests(RoundOutcome outcome) {
  final RoundOutcome(:tests, :suites, :failing, :counts) = outcome;
  return switch (tests) {
    TestStatus.pass when (counts?.passed ?? 0) != 0 => '测试 ${counts!.passed} 项通过',
    TestStatus.pass => suites > 1 ? '$suites 套测试通过' : '测试通过',
    TestStatus.fail when suites > 1 => '$failing/$suites 套测试未通过',
    TestStatus.fail => (counts?.failed ?? 0) != 0 ? '测试 ${counts!.failed} 项未通过' : '测试未通过',
    TestStatus.running => '测试尚未结束',
    _ => '未运行测试',
  };
}

/// 輪末那一行與「下一个待处理」的小字：說明灰，數字等寬。
TextStyle codaText(BuildContext context, {Color? color, double size = 12.5}) {
  final k = cssPx(context);
  return TapText.sans(
    size * k,
    height: 20 * k,
    color: color ?? TapTheme.colorsOf(context).mutedFg,
  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
}

/// 那一行裡可以點的文字：平常跟旁邊的字一樣大小，滑過才有淡灰底。左右各往外多出 6，字的位置跟不能點的一樣。
class CodaLink extends StatefulWidget {
  const CodaLink({
    super.key,
    required this.label,
    required this.onTap,
    required this.builder,
    this.color,
    this.on = false,
    this.tip = '',
    this.horizontalPadding,
  });

  /// 讀屏讀的整句。
  final String label;
  final String tip;
  final VoidCallback onTap;

  /// 平常的字色；沒給時是次要文字的顏色。滑過、或它的小框開著（[on]）時是正文色。
  final Color? color;
  final bool on;
  final double? horizontalPadding;
  final Widget Function(BuildContext context, Color color) builder;

  @override
  State<CodaLink> createState() => _CodaLinkState();
}

class _CodaLinkState extends State<CodaLink> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final lit = widget.on || (_hover && !touch);
    final radius = TapSizes.radiusXs * k;
    // 指定了顏色的（測試沒過的紅）滑過時不改色，只加淡灰底。
    final color = widget.color ?? (lit ? c.fg : c.fg2);
    return TitleTip(
      message: widget.tip,
      child: FocusTap(
        onTap: widget.onTap,
        radius: radius,
        unit: k,
        child: Semantics(
          button: true,
          container: true,
          label: widget.label,
          onTap: widget.onTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: Container(
                height: (touch ? 32 : 24) * k,
                // 手機一整行 42 高都點得到（淡灰底仍是 32）：往外擴的命中範圍會被外層擋住，所以真的佔這麼高。
                margin: EdgeInsets.symmetric(vertical: touch ? 5 : 0),
                padding: EdgeInsets.symmetric(horizontal: (widget.horizontalPadding ?? 6) * k),
                decoration: lit ? BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(radius)) : null,
                // 只有字那麼寬：Container 的 alignment 會撐滿一整行，每一段就各佔一行了。
                child: Align(widthFactor: 1, child: widget.builder(context, color)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一行小字放不下就折行，最後一個孩子貼著它那一行的右緣（CSS 的 `flex-wrap: wrap` 加最後一項 `margin-left: auto`）：寬的
/// 畫面上文字在左、按鈕在右，手機上折成兩行時按鈕仍在右邊。
class TrailingWrap extends MultiChildRenderObjectWidget {
  const TrailingWrap({super.key, required this.spacing, this.runSpacing = 0, required super.children});

  final double spacing;
  final double runSpacing;

  @override
  RenderTrailingWrap createRenderObject(BuildContext context) => RenderTrailingWrap(spacing, runSpacing);

  @override
  void updateRenderObject(BuildContext context, RenderTrailingWrap renderObject) => renderObject
    ..spacing = spacing
    ..runSpacing = runSpacing;
}

class _TrailingData extends ContainerBoxParentData<RenderBox> {}

class RenderTrailingWrap extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _TrailingData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _TrailingData> {
  RenderTrailingWrap(this._spacing, this._runSpacing);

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

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _TrailingData) child.parentData = _TrailingData();
  }

  Size _arrange(BoxConstraints box, Size Function(RenderBox child, BoxConstraints box) size, {required bool place}) {
    final width = box.maxWidth;
    final inner = BoxConstraints(maxWidth: width);
    var y = 0.0, x = 0.0, tall = 0.0;
    var run = <(RenderBox, Size, double)>[];
    void close() {
      if (place) {
        for (final (child, size, left) in run) {
          (child.parentData! as _TrailingData).offset = Offset(left, y + (tall - size.height) / 2);
        }
      }
      y += tall;
      run = [];
      x = tall = 0;
    }

    for (var child = firstChild; child != null; child = childAfter(child)) {
      final own = size(child, inner);
      if (own.isEmpty) {
        if (place) (child.parentData! as _TrailingData).offset = Offset(x, y);
        continue;
      }
      if (run.isNotEmpty && x + _spacing + own.width > width + 0.01) {
        close();
        y += _runSpacing;
      }
      final left = run.isEmpty ? 0.0 : x + _spacing;
      run.add((child, own, child == lastChild && width.isFinite ? math.max(left, width - own.width) : left));
      x = left + own.width;
      tall = math.max(tall, own.height);
    }
    close();
    return box.constrain(Size(width.isFinite ? width : x, y));
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      _arrange(constraints, (child, box) => child.getDryLayout(box), place: false);

  @override
  void performLayout() => size = _arrange(constraints, (child, box) {
    child.layout(box, parentUsesSize: true);
    return child.size;
  }, place: true);

  @override
  double computeMinIntrinsicWidth(double height) {
    var width = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      width = math.max(width, child.getMinIntrinsicWidth(double.infinity));
    }
    return width;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    var width = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      width += child.getMaxIntrinsicWidth(double.infinity) + (child == firstChild ? 0 : _spacing);
    }
    return width;
  }

  @override
  double computeMinIntrinsicHeight(double width) => getDryLayout(BoxConstraints(maxWidth: width)).height;

  @override
  double computeMaxIntrinsicHeight(double width) => getDryLayout(BoxConstraints(maxWidth: width)).height;

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}
