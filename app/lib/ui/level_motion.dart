// 選單、小框換一層的過場（網頁端 menuLevel.tsx 的 useLevelMotion）：框的大小從上一層的平滑變成這一層的（錨點那一邊
// 不動：狀態列的小框底邊貼著按鈕，往上長；內容靠上，還沒長出來的部分裁掉），這一層的內容淡入、從右邊滑入 20，
// 返回上一層時從左邊滑入，240ms。只有換層時才過場，同一層裡長高、變矮（確認展開、多一行說明）照網頁端直接變；
// 上一次還沒做完又換層（連點）時從現在過場到的大小接著變。減少動態效果時不動。
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart' show tapEase;

/// 換一層的過場有多長（網頁端的 LEVEL_MS）。
const levelTime = Duration(milliseconds: 240);

class LevelMotion extends StatefulWidget {
  const LevelMotion({super.key, required this.level, required this.depth, required this.child});

  /// 換了就是換了一層。
  final Object level;

  /// 比上一層深是往下一層（從右邊滑入），淺是返回（從左邊滑入）。
  final int depth;
  final Widget child;

  @override
  State<LevelMotion> createState() => _LevelMotionState();
}

class _LevelMotionState extends State<LevelMotion> with SingleTickerProviderStateMixin {
  late final _move = AnimationController(vsync: this, duration: levelTime, value: 1)
    ..addStatusListener((status) {
      // 過場做完：之後照內容的大小，不再過場。
      if (status == AnimationStatus.completed && mounted) setState(() => _from = null);
    });
  late final _curve = CurvedAnimation(parent: _move, curve: tapEase);
  final _box = GlobalKey();
  var _slide = 20.0;

  /// 換層那一刻框的大小（過場從它變成這一層的）；沒有在過場時是 null。
  Size? _from;

  @override
  void didUpdateWidget(LevelMotion old) {
    super.didUpdateWidget(old);
    if (old.level == widget.level) return;
    _slide = widget.depth >= old.depth ? 20 : -20;
    if (MediaQuery.disableAnimationsOf(context)) {
      _from = null;
      _move.value = 1;
      return;
    }
    // 上一層畫好的大小（過場中就是現在過場到的大小）。
    final box = _box.currentContext?.findRenderObject();
    _from = box is RenderBox && box.hasSize ? box.size : null;
    _move.forward(from: 0);
  }

  @override
  void dispose() {
    _curve.dispose();
    _move.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _Resize(
    key: _box,
    from: _from,
    progress: _curve,
    child: AnimatedBuilder(
      animation: _curve,
      builder: (context, child) => Transform.translate(offset: Offset(_slide * (1 - _curve.value), 0), child: child),
      child: FadeTransition(
        opacity: _curve,
        child: KeyedSubtree(key: ValueKey(widget.level), child: widget.child),
      ),
    ),
  );
}

/// 框的大小：過場中從 `from` 照 `progress` 變成內容的大小，內容靠左上、超出的裁掉；沒有 `from` 時就是內容的大小。
class _Resize extends SingleChildRenderObjectWidget {
  const _Resize({super.key, required this.from, required this.progress, required super.child});

  final Size? from;
  final Animation<double> progress;

  @override
  _RenderResize createRenderObject(BuildContext context) => _RenderResize(from, progress);

  @override
  void updateRenderObject(BuildContext context, _RenderResize renderObject) => renderObject
    ..from = from
    ..progress = progress;
}

class _RenderResize extends RenderProxyBox {
  _RenderResize(this._from, this._progress);

  Size? _from;
  set from(Size? value) {
    if (value == _from) return;
    _from = value;
    markNeedsLayout();
  }

  Animation<double> _progress;
  set progress(Animation<double> value) {
    if (value == _progress) return;
    if (attached) {
      _progress.removeListener(markNeedsLayout);
      value.addListener(markNeedsLayout);
    }
    _progress = value;
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _progress.addListener(markNeedsLayout);
  }

  @override
  void detach() {
    _progress.removeListener(markNeedsLayout);
    super.detach();
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints, parentUsesSize: true);
    final from = _from;
    size = constraints.constrain(from == null ? child.size : Size.lerp(from, child.size, _progress.value)!);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null) return;
    if (child.size.width <= size.width && child.size.height <= size.height) {
      _clip.layer = null;
      context.paintChild(child, offset);
      return;
    }
    _clip.layer = context.pushClipRect(needsCompositing, offset, Offset.zero & size, (context, offset) {
      context.paintChild(child, offset);
    }, oldLayer: _clip.layer);
  }

  final _clip = LayerHandle<ClipRectLayer>();

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }
}
