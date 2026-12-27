// 問的那句停在頁頂：往下讀一輪回覆時，你的那句話停在頁頂、只剩一行，下一句接近時把它往上推走；背後是一段往下淡出的頁面
// 底色，正文從底下經過。停哪一句、推到哪裡的規則在 logic/question_pin.dart。
//
// 為什麼要自己排：停著的那一句是疊在清單上面的另一份，照一般的做法（捲動後量位置、下一格再擺）會比內容慢一格，被推走時
// 看得到縫忽大忽小。[QuestionPin] 把清單與停著的那一句放在同一個版面裡：先排清單，照剛排好的位置決定停哪一句、推到哪裡，
// 再排那一句，全部在同一格。串流變長、往前讀、改視窗大小、鍵盤升起時清單都會重排，這裡就跟著重算，不必各自接通知。
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../logic/question_pin.dart';
import '../../ui/scroll_anchor.dart';

/// 停哪一句要看的資料（清單每次重畫時換一份）：每一輪的開頭在第幾個單位、單位的 key 是第幾個單位。
class PinTurns {
  PinTurns({required this.turns, required this.units, required this._ask, this.earlier = false});

  final List<int> turns;
  final Map<String, int> units;

  /// 那一輪的開頭是不是畫成你的泡泡：要解析訊息才知道，停到它時才問，問過的記著。
  final bool Function(int turn) _ask;
  final _asked = <int, bool>{};
  bool ask(int turn) => _asked[turn] ??= _ask(turn);

  /// 讀進來的第一輪之前還有內容，而且知道那一句問什麼。
  final bool earlier;
}

/// 停著的那一句拿到的限制：多帶著是第幾輪，換了一輪（或沒有）時 [LayoutBuilder] 才重畫。
class _PinConstraints extends BoxConstraints {
  const _PinConstraints({required super.minWidth, required super.maxWidth, required this.turn});

  final int? turn;

  @override
  bool operator ==(Object other) =>
      other is _PinConstraints &&
      other.turn == turn &&
      other.minWidth == minWidth &&
      other.maxWidth == maxWidth &&
      other.minHeight == minHeight &&
      other.maxHeight == maxHeight;

  @override
  int get hashCode => Object.hash(turn, minWidth, maxWidth);
}

enum _Slot { list, pin }

/// 清單 [list] 上面停著 [pin] 畫的那一句（給第幾輪，-1 是讀進來的第一輪再前面那一輪）。
class QuestionPin extends StatelessWidget {
  const QuestionPin({
    super.key,
    required this.anchor,
    required this.turns,
    required this.stick,
    required this.height,
    required this.gap,
    required this.unit,
    required this.color,
    required this.bottom,
    required this.pin,
    required this.list,
  });

  /// 清單的捲動錨點：每一項這時在哪裡向它問（要包著 [ScrollAnchorBox]，tag 是單位的 key）。
  final ScrollAnchorController anchor;
  final PinTurns turns;

  /// 停在頁頂往下多少、停著的那一行大約多高（排過之後照實際的）、跟下一句至少隔多遠。
  final double stick;
  final double height;
  final double gap;

  /// 一個 CSS 像素多長。
  final double unit;

  /// 頁面的底色；底是漸層、圖檔或半透明時是 null，改成讓清單自己在頂端淡出。
  final Color? color;

  /// 停著的那一句的下緣（沒有停著是 0）：頁頂浮著的按鈕照它往下讓。畫完才更新。
  final ValueNotifier<double> bottom;

  final Widget Function(BuildContext context, int turn, double width) pin;
  final Widget list;

  @override
  Widget build(BuildContext context) => _PinLayout(
    anchor: anchor,
    turns: turns,
    stick: stick,
    height: height,
    gap: gap,
    unit: unit,
    color: color,
    bottom: bottom,
    list: list,
    pin: LayoutBuilder(
      builder: (context, constraints) => switch (constraints) {
        _PinConstraints(:final turn?, :final maxWidth) => RepaintBoundary(child: pin(context, turn, maxWidth)),
        _ => const SizedBox.shrink(),
      },
    ),
  );
}

class _PinLayout extends SlottedMultiChildRenderObjectWidget<_Slot, RenderBox> {
  const _PinLayout({
    required this.anchor,
    required this.turns,
    required this.stick,
    required this.height,
    required this.gap,
    required this.unit,
    required this.color,
    required this.bottom,
    required this.list,
    required this.pin,
  });

  final ScrollAnchorController anchor;
  final PinTurns turns;
  final double stick, height, gap, unit;
  final Color? color;
  final ValueNotifier<double> bottom;
  final Widget list, pin;

  @override
  Iterable<_Slot> get slots => _Slot.values;

  @override
  Widget childForSlot(_Slot slot) => slot == _Slot.list ? list : pin;

  @override
  RenderQuestionPin createRenderObject(BuildContext context) =>
      RenderQuestionPin(anchor, turns, stick, height, gap, unit, color, bottom);

  @override
  void updateRenderObject(BuildContext context, RenderQuestionPin renderObject) =>
      renderObject.update(anchor, turns, stick, height, gap, unit, color, bottom);
}

class RenderQuestionPin extends RenderBox with SlottedContainerRenderObjectMixin<_Slot, RenderBox> {
  RenderQuestionPin(
    this._anchor,
    this._turns,
    this._stick,
    this._guess,
    this._gap,
    this._unit,
    this._color,
    this._bottom,
  );

  ScrollAnchorController _anchor;
  PinTurns _turns;
  double _stick, _guess, _gap, _unit;
  Color? _color;
  ValueNotifier<double> _bottom;

  /// 停著的那一行實際多高（排過才知道）。
  double? _height;

  PinSpot? _spot;

  /// 現在停著的那一句（測試用）。
  @visibleForTesting
  PinSpot? get spot => _spot;

  var _told = 0.0;
  var _telling = false;

  RenderBox? get _list => childForSlot(_Slot.list);
  RenderBox? get _pin => childForSlot(_Slot.pin);

  void update(
    ScrollAnchorController anchor,
    PinTurns turns,
    double stick,
    double height,
    double gap,
    double unit,
    Color? color,
    ValueNotifier<double> bottom,
  ) {
    if (_guess != height) _height = null;
    if ((_color == null) != (color == null)) markNeedsCompositingBitsUpdate();
    _anchor = anchor;
    _turns = turns;
    _stick = stick;
    _guess = height;
    _gap = gap;
    _unit = unit;
    _color = color;
    _bottom = bottom;
    markNeedsLayout();
  }

  @override
  bool get alwaysNeedsCompositing => _color == null;

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! BoxParentData) child.parentData = BoxParentData();
  }

  @override
  void performLayout() {
    size = constraints.biggest;
    // 高度放寬、要讀它的大小：清單捲動時只重排自己，這樣才會一路排到這裡（限制是剛好那麼大時會停在中途）。
    _list?.layout(constraints.loosen(), parentUsesSize: true);
    final height = _height ?? _guess;
    final spot = _spot = questionPin(
      turns: _turns.turns,
      ask: _turns.ask,
      shown: {for (final MapEntry(key: tag, value: span) in _anchor.spans().entries) ?_turns.units[tag]: span},
      stick: _stick,
      height: height,
      gap: _gap,
      earlier: _turns.earlier,
    );
    final pin = _pin;
    if (pin != null) {
      pin.layout(_PinConstraints(minWidth: size.width, maxWidth: size.width, turn: spot?.turn), parentUsesSize: true);
      if (spot != null) {
        (pin.parentData! as BoxParentData).offset = Offset(0, spot.top);
        if ((pin.size.height - height).abs() > 0.5 && _height != pin.size.height) {
          // 估的高度不對（第一次、字級或主題變了）：照實際的再排一次，只會發生一次。
          _height = pin.size.height;
          SchedulerBinding.instance.addPostFrameCallback((_) {
            if (attached) markNeedsLayout();
          });
        }
      }
    }
    _tell(spot == null ? 0 : _stick + height);
  }

  /// 畫完再說停著的那一句到哪裡（排版中不能讓別的元件重畫）。
  void _tell(double bottom) {
    if (_told == bottom && !_telling) return;
    _told = bottom;
    if (_telling) return;
    _telling = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _telling = false;
      if (attached) _bottom.value = _told;
    });
  }

  double get _edge => _spot == null ? 0 : _spot!.top + (_height ?? _guess);

  @override
  void paint(PaintingContext context, Offset offset) {
    final list = _list;
    final spot = _spot;
    final edge = _edge;
    void body(PaintingContext context, Offset offset) {
      if (list != null) context.paintChild(list, offset);
    }

    if (spot == null) {
      layer = null;
      return body(context, offset);
    }
    final solid = edge + 4 * _unit;
    final end = edge + pinTail * _unit;
    final area = Rect.fromLTWH(0, 0, size.width, end);
    final color = _color;
    if (color != null) {
      layer = null;
      body(context, offset);
      if (spot.hide > 0) {
        Color tone(double share) => color.withValues(alpha: color.a * share);
        context.canvas.drawRect(
          area.shift(offset),
          Paint()
            ..shader = ui.Gradient.linear(
              offset,
              offset.translate(0, end),
              [tone(spot.hide), tone(spot.hide), tone(spot.cover), tone(0)],
              [0, (edge / end).clamp(0.0, 1.0), (solid / end).clamp(0.0, 1.0), 1],
            ),
        );
      }
    } else {
      // 頁面的底不是一個顏色：清單自己在頂端淡出，露出原本的底。
      const full = Color(0xff000000);
      Color tone(double share) => full.withValues(alpha: 1 - share);
      final mask = (layer as ShaderMaskLayer?) ?? ShaderMaskLayer();
      mask
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(0, end),
          [tone(spot.hide), tone(spot.hide), tone(spot.cover), full],
          [0, (edge / end).clamp(0.0, 1.0), (solid / end).clamp(0.0, 1.0), 1],
        )
        ..maskRect = offset & size
        ..blendMode = BlendMode.dstIn;
      layer = mask;
      context.pushLayer(mask, body, offset);
    }
    final pin = _pin;
    if (pin == null) return;
    // 被推走時不能畫到頁面上面的標題列。
    void draw(PaintingContext context, Offset offset) => context.paintChild(pin, offset + Offset(0, spot.top));
    if (spot.top >= 0) {
      draw(context, offset);
    } else {
      _clip.layer = context.pushClipRect(true, offset, Offset.zero & size, draw, oldLayer: _clip.layer);
    }
  }

  final _clip = LayerHandle<ClipRectLayer>();

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final pin = _pin;
    final spot = _spot;
    if (pin != null && spot != null) {
      final hit = result.addWithPaintOffset(
        offset: Offset(0, spot.top),
        position: position,
        hitTest: (result, position) => pin.hitTest(result, position: position),
      );
      if (hit) return true;
    }
    return _list?.hitTest(result, position: position) ?? false;
  }

  @override
  void applyPaintTransform(RenderObject child, Matrix4 transform) {
    final offset = (child.parentData! as BoxParentData).offset;
    transform.translateByDouble(offset.dx, offset.dy, 0, 1);
  }

  @override
  double computeMinIntrinsicWidth(double height) => 0;
  @override
  double computeMaxIntrinsicWidth(double height) => 0;
  @override
  double computeMinIntrinsicHeight(double width) => 0;
  @override
  double computeMaxIntrinsicHeight(double width) => 0;

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;
}

/// 停著的那一句可以按：[onTap] 回到這一輪的開頭；在它上面滾滾輪、上下滑照樣捲動清單（[scroll]）。讀屏只念按鈕的名稱，
/// 句子本身在清單裡，不重複念。
class PinnedQuestion extends StatefulWidget {
  const PinnedQuestion({super.key, required this.scroll, required this.onTap, required this.child});

  final ScrollController scroll;
  final VoidCallback onTap;
  final Widget child;

  @override
  State<PinnedQuestion> createState() => _PinnedQuestionState();
}

class _PinnedQuestionState extends State<PinnedQuestion> {
  Drag? _drag;

  ScrollPosition? get _position => widget.scroll.positions.length == 1 ? widget.scroll.position : null;

  void _wheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (event) {
      final moved = PointerEvent.transformDeltaViaPositions(
        untransformedEndPosition: event.position,
        untransformedDelta: (event as PointerScrollEvent).scrollDelta,
        transform: event.transform,
      );
      // 清單是反過來的：往下滾是位置變小。
      _position?.pointerScroll(-moved.dy);
    });
  }

  @override
  void dispose() {
    _drag?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    button: true,
    label: '回到这一轮的开头',
    onTap: widget.onTap,
    excludeSemantics: true,
    child: Listener(
      onPointerSignal: _wheel,
      child: MouseRegion(
        hitTestBehavior: HitTestBehavior.deferToChild,
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.deferToChild,
          excludeFromSemantics: true,
          supportedDevices: const {
            PointerDeviceKind.touch,
            PointerDeviceKind.stylus,
            PointerDeviceKind.invertedStylus,
            PointerDeviceKind.trackpad,
            PointerDeviceKind.mouse,
          },
          onTap: widget.onTap,
          onVerticalDragStart: (details) => _drag = _position?.drag(details, () => _drag = null),
          onVerticalDragUpdate: (details) => _drag?.update(details),
          onVerticalDragEnd: (details) => _drag?.end(details),
          onVerticalDragCancel: () => _drag?.cancel(),
          child: widget.child,
        ),
      ),
    ),
  );
}
