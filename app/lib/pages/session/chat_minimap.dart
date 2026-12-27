// 對話右緣的縮影怎麼畫、怎麼操作（一行字一道細線，資料與估算在 logic/chat_minimap.dart）。電腦版接在 turn_rail.dart 的
// [DeskTurnRail]（多了提問清單、詳情與鍵盤），觸控是這裡的 [TouchMinimap]：只在捲動時出現。
//
// 縮影疊在清單上面、佔整個對話區的高度，自己照內容多長決定畫在中間的哪一段（[MinimapScene]）：捲動時只重畫這一層，清單與外層
// 都不必重建。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/chat_minimap.dart';
import '../../logic/format.dart' show clock;
import '../../logic/turn_rail.dart' show RailPrompt, buckets, railText;
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/scroll_anchor.dart' show ScrollAnchorController;
import '../../ui/theme_surface.dart';
import 'turn_rail.dart' show RailModel;

/// 縮影要的東西（對話視圖給，同一個對話一直是同一份）。
class MinimapSource {
  const MinimapSource({
    required this.rows,
    required this.changed,
    required this.scroll,
    required this.anchor,
    required this.model,
    required this.onSeek,
    required this.onAsk,
    required this.onReach,
  });

  final ChatRows rows;

  /// 內容或高度變了（捲動不算）。
  final Listenable changed;
  final ScrollController scroll;
  final ScrollAnchorController anchor;
  final RailModel model;

  /// 把某一項的某個比例處捲到對話區的中間（一格就到，不做動畫：拖動時跟著手指）。
  final void Function(String key, double share) onSeek;

  /// 跳到你的某一則話：停在頁頂、閃一下。
  final ValueChanged<String> onAsk;

  /// 跳到整段對話的第幾輪（從 0 算）；還沒讀進來的先往前讀到它。
  final ValueChanged<int> onReach;
}

/// 縮影這一刻畫在哪裡、畫哪幾道線。拖動時（[hold] 到 [release]）一直用按下那一刻的那一份：讀進更早的內容、估的高度修正都等
/// 放開才換，手指底下的位置不會跳走。
class MinimapScene {
  MinimapScene(this.source);

  final MinimapSource source;

  MiniMap? _map;
  List<MiniMark> _marks = const [];
  var _version = -1;
  Size _size = Size.zero;
  double _unit = 1;
  var _held = false;
  var _grab = 0.0;

  /// 縮影的上緣與高度（這一層的座標）；高度是 0 時不顯示。
  double top = 0;
  double height = 0;

  MiniMap? get map => _map;
  List<MiniMark> get marks => _marks;
  bool get held => _held;

  void layout(Size size, double unit) {
    if (_held || (_version == source.rows.version && _size == size && _unit == unit)) return;
    _version = source.rows.version;
    _size = size;
    _unit = unit;
    final map = _map = source.rows.map();
    height = minimapHeight(map.total, size.height);
    // 對話區的中間偏上 24：下面有膠囊與輸入卡，看起來才在正中。
    top = math.max(8 * unit, (size.height - height) / 2 - 24 * unit);
    _marks = map.marks(height, pitch: 3 * unit, askPitch: 8 * unit);
  }

  double get scale => height <= 0 || _map == null ? 1 : height / _map!.total;

  bool covers(double y, {double slack = 6}) => height > 0 && y >= top - slack && y <= top + height + slack;

  /// 這一層的高度 [y] 是整段對話的哪裡。
  double contentAt(double y) => (y - top).clamp(0.0, height) / scale;

  /// 看得到的那一段在縮影裡從哪裡到哪裡（這一層的座標）：照清單真的排出來的位置，不照捲動位置換算（清單總長是估的）。
  ({double from, double to})? range() {
    final map = _map;
    // 換成另一份清單的那一格，新舊兩份會同時掛在捲動控制器上：先不標，下一格就只剩一份。
    final position = source.scroll.positions.length == 1 ? source.scroll.position : null;
    if (map == null || height <= 0 || position == null || !position.hasViewportDimension) return null;
    final view = position.viewportDimension;
    ({Object key, double top, double bottom})? first, last;
    for (final MapEntry(:key, value: span) in source.anchor.spans().entries) {
      if (span.bottom <= 0 || span.top >= view) continue;
      if (first == null || span.top < first.top) first = (key: key, top: span.top, bottom: span.bottom);
      if (last == null || span.bottom > last.bottom) last = (key: key, top: span.top, bottom: span.bottom);
    }
    if (first == null || last == null) return null;
    double? edge(({Object key, double top, double bottom}) span, double y) {
      final tall = span.bottom - span.top;
      final at = map.at('${span.key}', tall <= 0 ? 0 : ((y - span.top) / tall).clamp(0.0, 1.0));
      if (at == null) return null;
      final beyond = y < span.top ? y - span.top : math.max(0.0, y - span.bottom);
      return (at + beyond).clamp(0.0, map.total) * scale + top;
    }

    final from = edge(first, 0);
    final to = edge(last, view);
    if (from == null || to == null) return null;
    // 很長的對話裡一頁不到一個像素：至少亮兩道線，看得出在哪裡。
    final least = 6 * _unit;
    if (to - from >= least) return (from: from, to: to);
    final start = ((from + to - least) / 2).clamp(top, math.max(top, top + height - least)).toDouble();
    return (from: start, to: start + least);
  }

  /// 高 [y] 的地方是整段對話的第幾輪。
  int? turnAt(double y) => _map?.turn(contentAt(y));

  /// 某一輪的提問在縮影的哪裡；還沒讀進來的照估的。
  double? turnY(int turn) {
    final map = _map;
    final at = map?.turnTop(turn);
    return at == null ? null : top + at * scale;
  }

  /// 點了 [y]：離你的某一句近（4 以內）就跳到那一句，不然把那一處捲到中間。
  void tap(double y) {
    final map = _map;
    if (map == null) return;
    MiniMark? near;
    for (final mark in _marks) {
      if (mark.kind != MiniKind.ask) continue;
      final away = (mark.y + top - y).abs();
      if (away <= 4 * _unit && (near == null || away < (near.y + top - y).abs())) near = mark;
    }
    final spot = map.spot(near == null ? contentAt(y) : near.y / scale);
    if (spot?.round case final round?) return source.onReach(round);
    if (near != null && spot?.key != null) return source.onAsk(spot!.key!);
    _go(y);
  }

  /// 開始拖動：按在看得到的那一段上時，那一段跟著手指走（不先跳一下）。
  void hold(double y) {
    _held = true;
    final range = this.range();
    _grab = range != null && y >= range.from - 4 * _unit && y <= range.to + 4 * _unit
        ? y - (range.from + range.to) / 2
        : 0;
    drag(y);
  }

  void drag(double y) {
    if (_held) _go(y - _grab);
  }

  /// 放開；停在還沒讀進來的那一段時，往前讀到那一輪。
  void release(double? y) {
    if (!_held) return;
    _held = false;
    _version = -1;
    final round = y == null ? null : _map?.spot(contentAt(y - _grab))?.round;
    if (round != null) source.onReach(round);
  }

  /// 對話的中間捲到 [y] 那裡；還沒讀進來的那一段先停在讀進來的最前面。
  void _go(double y) {
    final map = _map;
    final spot = map?.spot(contentAt(y));
    if (map == null || spot == null) return;
    final key = spot.key ?? map.oldest;
    if (key != null) source.onSeek(key, spot.key == null ? 0 : spot.share);
  }
}

/// 縮影的線：靠右對齊，長度照那一行多長；你的話 2 高，等待處理 2 高、琥珀色，看得到的那一段較深，其餘較淡。滑過
/// （[lens]）時附近的線加長。
class MinimapPainter extends CustomPainter {
  MinimapPainter({
    required this.scene,
    required this.lens,
    required this.unit,
    required this.touch,
    required this.stretch,
    required this.colors,
    required this.label,
    required this.onTurn,
  }) : super(repaint: Listenable.merge([scene.source.scroll, scene.source.changed, lens]));

  final MinimapScene scene;
  final ValueListenable<double?> lens;
  final double unit;
  final bool touch;

  /// 滑過的地方最多加長多少。
  final double stretch;
  final MinimapColors colors;

  /// 讀屏：第幾輪的名稱、點了跳到那一輪。
  final String Function(int turn) label;
  final ValueChanged<int> onTurn;

  @override
  void paint(Canvas canvas, Size size) {
    scene.layout(size, unit);
    if (scene.height <= 0) return;
    final range = scene.range();
    final lens = this.lens.value;
    final right = size.width - (touch ? 2 : 10) * unit;
    final short = (touch ? 3 : 4) * unit;
    final long = (touch ? 5 : 15) * unit;
    final paint = Paint();
    for (final mark in scene.marks) {
      final y = scene.top + mark.y;
      final seen = range != null && y >= range.from && y <= range.to;
      final near = lens == null ? 0.0 : math.exp(-math.pow((y - lens) / (13 * unit), 2));
      final length = short + long * mark.length + near * stretch;
      final thick = (mark.kind == MiniKind.text ? 1 : 2) * unit;
      paint.color = switch (mark.kind) {
        MiniKind.ask => seen ? colors.ask : colors.asked,
        MiniKind.wait => colors.wait,
        MiniKind.text => seen ? colors.seen : colors.rest,
      };
      canvas.drawRect(Rect.fromLTWH(right - length, y - thick / 2, length, thick), paint);
    }
  }

  /// 每一輪一個節點；一條放不下時幾輪併成一個（提問清單裡每一輪都有）。
  @override
  SemanticsBuilderCallback get semanticsBuilder => (size) {
    scene.layout(size, unit);
    final total = scene.source.model.total;
    if (scene.height <= 0 || total <= 0) return const [];
    final turns = buckets(total, math.max(1, (scene.height / (4 * unit)).floor()));
    return [
      for (final (index, turn) in turns.indexed)
        CustomPainterSemantics(
          key: ValueKey(turn),
          rect: Rect.fromLTRB(
            0,
            scene.top + scene.height * index / turns.length,
            size.width,
            scene.top + scene.height * (index + 1) / turns.length,
          ),
          properties: SemanticsProperties(
            button: true,
            label: label(turn),
            textDirection: TextDirection.ltr,
            onTap: () => onTurn(turn),
          ),
        ),
    ];
  };

  @override
  bool shouldRepaint(MinimapPainter oldDelegate) => true;

  @override
  bool shouldRebuildSemantics(MinimapPainter oldDelegate) => true;
}

/// 只有縮影那一段接得到指標，其他地方讓給底下的對話。[below] 是下面再多算多少（電腦的提問清單按鈕）。
class MinimapRegion extends SingleChildRenderObjectWidget {
  const MinimapRegion({super.key, required this.scene, this.below = 0, required Widget super.child});

  final MinimapScene scene;
  final double below;

  @override
  RenderMinimapRegion createRenderObject(BuildContext context) => RenderMinimapRegion(scene, below);

  @override
  void updateRenderObject(BuildContext context, RenderMinimapRegion renderObject) => renderObject
    ..scene = scene
    ..below = below;
}

class RenderMinimapRegion extends RenderProxyBox {
  RenderMinimapRegion(this.scene, this.below);

  MinimapScene scene;
  double below;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      (scene.covers(position.dy) || (below > 0 && scene.covers(position.dy - below))) &&
      super.hitTest(result, position: position);
}

/// 滑過時的提示：那一輪什麼時候、問了什麼（最多兩行）。
class MinimapTip extends StatelessWidget {
  const MinimapTip({super.key, required this.model, required this.turn, required this.unit, required this.width});

  final RailModel model;
  final int turn;
  final double unit;
  final double width;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final at = turn - model.base;
    final RailPrompt? prompt = at >= 0 && at < model.prompts.length ? model.prompts[at] : null;
    return IgnorePointer(
      child: ExcludeSemantics(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: width),
          child: GlassContainer(
            padding: EdgeInsets.symmetric(horizontal: 11 * unit, vertical: 7 * unit),
            decoration: surfaceDecoration(
              context,
              paint: ThemePaints.of(context).panel,
              color: c.panelBg,
              border: Border.all(color: c.border, width: unit),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * unit),
              boxShadow: TapTheme.of(context).shadows.shadowFloat,
              inset: TapTheme.of(context).shadows.floatInset,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  ['第 ${turn + 1} 轮', if (prompt?.at case final at?) clock(at)].join(' · '),
                  style: TapText.sans(
                    11.1429,
                    height: 11.1429 * 1.6,
                    color: c.mutedFg,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
                Text(
                  prompt == null ? '还没读进来，点一下读取并跳过去' : railText(prompt.text),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.0714, height: 12.0714 * 1.54, color: prompt == null ? c.mutedFg : c.fg),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 某一輪的名稱（讀屏）：第幾輪、提問的開頭；還沒讀進來的寫明點了會先讀進來。
String minimapTurnLabel(RailModel model, int turn) {
  const later = '还没读进来，点一下读取并跳过去';
  final at = turn - model.base;
  if (at < 0 || at >= model.prompts.length) return '第 ${turn + 1} 轮（$later）';
  final head = railText(model.prompts[at].text, limit: 60);
  return turn < model.before ? '第 ${turn + 1} 轮：$head（$later）' : '第 ${turn + 1} 轮：$head';
}

/// 看得到的那一段最深（[ask] 你的話、[seen] 內容），其餘淡一階（[asked]、[rest]）：讀到哪裡靠深淺，不另外畫框；
/// 你的話多的時候也不會整條都是黑的。
typedef MinimapColors = ({Color ask, Color asked, Color wait, Color seen, Color rest});

MinimapColors minimapColors(BuildContext context) {
  final c = TapTheme.colorsOf(context);
  return (
    ask: c.fg,
    asked: Color.lerp(c.borderStrong, c.mutedFg, 0.7)!,
    wait: c.warning,
    seen: c.fg2,
    rest: c.borderStrong,
  );
}

/// 提示放在 [lens] 那個高度的左邊，整張留在對話區裡。
class MinimapTipAt extends StatelessWidget {
  const MinimapTipAt({super.key, required this.y, required this.right, required this.child});

  final double y;
  final double right;
  final Widget child;

  @override
  Widget build(BuildContext context) => CustomSingleChildLayout(delegate: _TipLayout(y, right), child: child);
}

class _TipLayout extends SingleChildLayoutDelegate {
  const _TipLayout(this.y, this.right);

  final double y;
  final double right;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(maxWidth: math.max(0, constraints.maxWidth - right - 8), maxHeight: constraints.maxHeight);

  @override
  Offset getPositionForChild(Size size, Size child) => Offset(
    size.width - right - child.width,
    (y - child.height / 2).clamp(8.0, math.max(8.0, size.height - child.height - 8)),
  );

  @override
  bool shouldRelayout(_TipLayout old) => old.y != y || old.right != right;
}

/// 觸控的縮影：只在捲動時出現，停下約一秒後淡出。線都在對話欄右邊的留白裡，不蓋住文字。點一下跳到那裡；按住一下（[_hold]）再
/// 上下拖動翻頁：直接滑過去照樣是捲動對話，從右緣往左拉照樣是側邊欄，兩種手勢都不受影響。
class TouchMinimap extends StatefulWidget {
  const TouchMinimap({super.key, required this.source, required this.scrolling, this.onHold});

  final MinimapSource source;
  final ValueListenable<bool> scrolling;

  /// 按住、開始拖動之前。
  final VoidCallback? onHold;

  @override
  State<TouchMinimap> createState() => _TouchMinimapState();
}

class _TouchMinimapState extends State<TouchMinimap> {
  static const _hold = Duration(milliseconds: 220);
  static const _linger = Duration(seconds: 1);
  static const _width = 24.0;

  late var _scene = MinimapScene(widget.source);
  final _lens = ValueNotifier<double?>(null);
  var _shown = false;
  Timer? _fading;

  @override
  void initState() {
    super.initState();
    widget.scrolling.addListener(_scrolled);
  }

  @override
  void didUpdateWidget(TouchMinimap old) {
    super.didUpdateWidget(old);
    if (old.scrolling != widget.scrolling) {
      old.scrolling.removeListener(_scrolled);
      widget.scrolling.addListener(_scrolled);
    }
    if (old.source != widget.source) _scene = MinimapScene(widget.source);
  }

  @override
  void dispose() {
    widget.scrolling.removeListener(_scrolled);
    _fading?.cancel();
    _lens.dispose();
    super.dispose();
  }

  void _scrolled() {
    if (widget.scrolling.value) {
      _show();
    } else {
      _later();
    }
  }

  void _show() {
    _fading?.cancel();
    if (!_shown && mounted) setState(() => _shown = true);
  }

  void _later() {
    _fading?.cancel();
    if (_scene.held) return;
    _fading = Timer(_linger, () {
      if (mounted && !widget.scrolling.value) setState(() => _shown = false);
    });
  }

  void _end(double? y) {
    if (_scene.held) _scene.release(y);
    _lens.value = null;
    _later();
  }

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    return Stack(
      children: [
        Positioned(
          top: 0,
          bottom: 0,
          right: 0,
          width: _width,
          child: IgnorePointer(
            ignoring: !_shown,
            child: AnimatedOpacity(
              opacity: _shown ? 1 : 0,
              duration: still ? Duration.zero : (_shown ? TapMotion.fast : TapMotion.panel),
              curve: tapEase,
              child: MinimapRegion(
                scene: _scene,
                // 不擋住底下：從這裡開始滑照樣捲動對話。
                child: RawGestureDetector(
                  behavior: HitTestBehavior.translucent,
                  excludeFromSemantics: true,
                  gestures: {
                    TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                      TapGestureRecognizer.new,
                      (tap) => tap.onTapUp = (details) => _scene.tap(details.localPosition.dy),
                    ),
                    LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                      () => LongPressGestureRecognizer(duration: _hold),
                      (press) => press
                        ..onLongPressStart = (details) {
                          HapticFeedback.selectionClick();
                          widget.onHold?.call();
                          _show();
                          _lens.value = details.localPosition.dy;
                          _scene.hold(details.localPosition.dy);
                        }
                        ..onLongPressMoveUpdate = (details) {
                          _lens.value = details.localPosition.dy;
                          _scene.drag(details.localPosition.dy);
                        }
                        ..onLongPressEnd = ((details) => _end(details.localPosition.dy))
                        ..onLongPressCancel = () => _end(null),
                    ),
                  },
                  child: IgnorePointer(
                    child: CustomPaint(
                      size: Size.infinite,
                      painter: MinimapPainter(
                        scene: _scene,
                        lens: _lens,
                        unit: 1,
                        touch: true,
                        stretch: 9,
                        colors: minimapColors(context),
                        label: (turn) => minimapTurnLabel(widget.source.model, turn),
                        onTurn: widget.source.onReach,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            child: ValueListenableBuilder(
              valueListenable: _lens,
              builder: (context, y, _) {
                final turn = y == null ? null : _scene.turnAt(y);
                if (y == null || turn == null) return const SizedBox.shrink();
                final at = y.clamp(_scene.top, _scene.top + _scene.height);
                return MinimapTipAt(
                  y: at,
                  right: 36,
                  child: MinimapTip(model: widget.source.model, turn: turn, unit: 1, width: 250),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
