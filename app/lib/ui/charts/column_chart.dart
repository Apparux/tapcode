// 每桶一根的柱狀圖（從用量統計的 DailyChart、_Bar 抽出，畫法一模一樣）：上面寫刻度
// 上限，底下是柱子（每根可以堆好幾段：段間 2px 縫、最上面那段圓角 3、最寬 18、至少 2 高；選中的那一桶 --muted 的底），
// 最下面是刻度。點、拖或方向鍵選一桶（選哪一桶由呼叫的一方記，讀數列寫在圖的上面），讀屏照 slider 念。
// 面板的每桶序列先經 logic/chart_scale.dart 的 `windowSeries` 截到時間窗內（第一桶的起點可能早於窗的起點），刻度與提示照
// `bucketLabel` 與回應的 `window.bucket` 寫。
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../form.dart' show cssPx;
import '../key_focus.dart';
import '../menu_focus.dart' show FocusRing;
import '../swipe_yield.dart';

/// 一段：值與顏色。一桶的段照由上到下的順序給（最上面那段畫圓角）。
typedef ColumnSegment = ({double value, Color color});

class BucketColumnChart extends StatefulWidget {
  const BucketColumnChart({
    super.key,
    required this.count,
    required this.segments,
    required this.ceiling,
    required this.ceilingLabel,
    required this.selected,
    required this.onSelect,
    required this.semanticsLabel,
    required this.describe,
    required this.ticks,
    required this.tickLabel,
  });

  /// 有幾桶。
  final int count;

  /// 第 i 桶的段（由上到下）；值是 0 的段不畫。
  final List<ColumnSegment> Function(int index) segments;

  /// 刻度上限（logic/chart_scale.dart 的 `niceCeiling`）與它的寫法。
  final double ceiling;
  final String ceilingLabel;

  /// 選中的那一桶與換選的時候。
  final int selected;
  final ValueChanged<int> onSelect;

  /// 讀屏念的名稱與每一桶的說法。
  final String semanticsLabel;
  final String Function(int index) describe;

  /// 要標刻度的桶（最後一桶的刻度靠右）。
  final List<int> ticks;
  final String Function(int index) tickLabel;

  @override
  State<BucketColumnChart> createState() => _BucketColumnChartState();
}

class _BucketColumnChartState extends State<BucketColumnChart> {
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _choose(Offset local, double width) {
    if (width <= 0) return;
    final last = widget.count - 1;
    final at = (local.dx / width * widget.count).floor();
    widget.onSelect(at.clamp(0, last));
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final last = widget.count - 1;
    final index = widget.selected.clamp(0, last);
    final axis = TapText.sans(
      9.75,
      height: 14.625,
      color: c.mutedFg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.only(bottom: 2 * k),
          child: Text(widget.ceilingLabel, style: axis.copyWith(height: 1.2)),
        ),
        Semantics(
          slider: true,
          label: widget.semanticsLabel,
          value: widget.describe(index),
          increasedValue: index < last ? widget.describe(index + 1) : null,
          decreasedValue: index > 0 ? widget.describe(index - 1) : null,
          onIncrease: index < last ? () => widget.onSelect(index + 1) : null,
          onDecrease: index > 0 ? () => widget.onSelect(index - 1) : null,
          child: Focus(
            focusNode: _focus,
            onKeyEvent: (node, event) {
              if (event is KeyUpEvent) return KeyEventResult.ignored;
              final key = event.logicalKey;
              final next = key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowDown
                  ? index - 1
                  : key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.arrowUp
                  ? index + 1
                  : key == LogicalKeyboardKey.home
                  ? 0
                  : key == LogicalKeyboardKey.end
                  ? last
                  : null;
              if (next == null) return KeyEventResult.ignored;
              widget.onSelect(next.clamp(0, last));
              return KeyEventResult.handled;
            },
            // 用鍵盤移到時畫外框（`.usage-plot:focus-visible`：outline-offset 4、方角）；滑鼠按下拿到焦點時不畫。
            child: ListenableBuilder(
              listenable: Listenable.merge([_focus, KeyModality.instance.keyboard]),
              builder: (context, child) => FocusRing(
                on: _focus.hasPrimaryFocus && KeyModality.instance.keyboard.value,
                offset: 4,
                unit: k,
                child: child!,
              ),
              // 手機上拖著長條看每一桶：這一劃不拖動外層那一頁（ui/swipe_yield.dart）。
              child: LayoutBuilder(
                builder: (context, box) => SwipeYield(
                  yields: () => true,
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (event) {
                      _focus.requestFocus();
                      _choose(event.localPosition, box.maxWidth);
                    },
                    onPointerMove: (event) => _choose(event.localPosition, box.maxWidth),
                    onPointerHover: (event) => _choose(event.localPosition, box.maxWidth),
                    child: Container(
                      // `calc(92 * var(--u))` 跟著字級：照觸控的數寫、不乘 cssPx。
                      height: 92 * 13 / 14,
                      decoration: BoxDecoration(
                        border: Border(
                          top: BorderSide(color: c.border, width: k),
                          bottom: BorderSide(color: c.borderStrong, width: k),
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var position = 0; position < widget.count; position++)
                            Expanded(
                              child: _Column(
                                segments: widget.segments(position),
                                picked: position == index,
                                ceiling: widget.ceiling,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        // 刻度（`.usage-axis`）：最後一桶靠右，其他置中在那一桶。
        SizedBox(
          height: 18 * 13 / 14,
          child: LayoutBuilder(
            builder: (context, box) => Stack(
              clipBehavior: Clip.none,
              children: [
                for (final tick in widget.ticks)
                  if (tick == last)
                    Positioned(
                      right: 0,
                      top: 4 * k,
                      child: Text(widget.tickLabel(tick), style: axis),
                    )
                  else
                    Positioned(
                      left: (tick + 0.5) / widget.count * box.maxWidth,
                      top: 4 * k,
                      child: FractionalTranslation(
                        translation: const Offset(-0.5, 0),
                        child: Text(widget.tickLabel(tick), style: axis),
                      ),
                    ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 一桶的柱子（`.usage-bar`）：左右 1、段之間隔 2、上面圓角 4，選中的那桶 --muted 的底；每一段寬到 18、至少 2 高，最上面
/// 那段圓角 3。
class _Column extends StatelessWidget {
  const _Column({required this.segments, required this.picked, required this.ceiling});

  final List<ColumnSegment> segments;
  final bool picked;
  final double ceiling;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 1 * k),
      decoration: BoxDecoration(
        color: picked ? c.muted : null,
        borderRadius: BorderRadius.vertical(top: Radius.circular(TapSizes.radiusXs * 4 / 5 * k)),
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          double height(num value) => math.max(2 * k, value / ceiling * box.maxHeight);
          final shown = [
            for (final segment in segments)
              if (segment.value > 0) segment,
          ];
          return Column(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 2 * k,
            children: [
              for (final (position, segment) in shown.indexed)
                Center(
                  child: Container(
                    constraints: BoxConstraints(maxWidth: 18 * k),
                    height: height(segment.value),
                    decoration: BoxDecoration(
                      color: segment.color,
                      borderRadius: position == 0 ? BorderRadius.vertical(top: Radius.circular(3 * k)) : null,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
