// 會話的狀態點與連線點。對應 web/src/styles.css 的 `.glyph`（is-attention、is-flowing、is-exited、is-interrupted）
// 與 `.link-dot`（is-online、is-connecting、is-offline）。
import 'package:flutter/widgets.dart';

import '../api/events.dart';
import '../theme/theme.dart';

/// 會話的狀態（web/src/format.ts 的 SessionState）。
enum GlyphState { attention, flowing, running, exited, interrupted }

class StateGlyph extends StatefulWidget {
  const StateGlyph(this.state, {super.key, this.busy = false});

  final GlyphState state;

  /// 執行中的會話是否處於忙碌態（工作／思考／等待子代理）；false 表示空閒靜默運行中。
  final bool busy;

  @override
  State<StateGlyph> createState() => _StateGlyphState();
}

class _StateGlyphState extends State<StateGlyph> with SingleTickerProviderStateMixin {
  // 輸出中：外面一圈往外擴散、變淡（ripple，1.4 秒，ease-out）。
  late final _ripple = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(StateGlyph old) {
    super.didUpdateWidget(old);
    _sync();
  }

  void _sync() {
    if (widget.state == GlyphState.flowing) {
      if (!_ripple.isAnimating) _ripple.repeat();
    } else {
      _ripple.stop();
    }
  }

  @override
  void dispose() {
    _ripple.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    switch (widget.state) {
      case GlyphState.attention:
        return Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
        );
      case GlyphState.exited:
        return Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: c.ring, width: 1.5),
          ),
        );
      case GlyphState.interrupted:
        return SizedBox(
          width: 7,
          height: 7,
          child: Center(
            child: Container(
              height: 2,
              decoration: BoxDecoration(color: c.ring, borderRadius: BorderRadius.circular(1)),
            ),
          ),
        );
      case GlyphState.running:
        if (!widget.busy) {
          // 空閒運行中：5.5px 靜默柔綠灰圓點，不與忙碌中的品牌橘點爭奪視線。
          final idleColor = Color.lerp(c.mutedFg, c.success, 0.36) ?? c.mutedFg;
          return SizedBox(
            width: 7,
            height: 7,
            child: Center(
              child: Container(
                width: 5.5,
                height: 5.5,
                decoration: BoxDecoration(color: idleColor, shape: BoxShape.circle),
              ),
            ),
          );
        }
        return Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: c.brandFill, shape: BoxShape.circle),
        );
      case GlyphState.flowing:
        final dot = Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: c.brandFill, shape: BoxShape.circle),
        );
        return RepaintBoundary(
          child: SizedBox(
            width: 7,
            height: 7,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                dot,
                Positioned(
                  left: -1,
                  top: -1,
                  right: -1,
                  bottom: -1,
                  child: AnimatedBuilder(
                    animation: _ripple,
                    builder: (context, _) {
                      final t = Curves.easeOut.transform(_ripple.value);
                      return Opacity(
                        opacity: 0.8 * (1 - t),
                        child: Transform.scale(
                          scale: 1 + 1.4 * t,
                          child: Container(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: c.brand),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
    }
  }
}

/// 連線點：連上是綠的，連線中是淡的，斷線是紅的（1.2 秒閃一下）。
class LinkDot extends StatefulWidget {
  const LinkDot(this.link, {super.key, this.size = 6});

  final Link link;

  /// 直徑（網頁端 6px；滑鼠操作時呼叫的地方乘 desktopPx）。
  final double size;

  @override
  State<LinkDot> createState() => _LinkDotState();
}

class _LinkDotState extends State<LinkDot> with SingleTickerProviderStateMixin {
  // 一來一回共 1.2 秒（link-blink：50% 時 0.35）。
  late final _blink = AnimationController(vsync: this, duration: const Duration(milliseconds: 600));

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(LinkDot old) {
    super.didUpdateWidget(old);
    _sync();
  }

  void _sync() {
    if (widget.link == Link.offline) {
      if (!_blink.isAnimating) _blink.repeat(reverse: true);
    } else {
      _blink
        ..stop()
        ..value = 0;
    }
  }

  @override
  void dispose() {
    _blink.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final color = switch (widget.link) {
      Link.online => c.success,
      Link.connecting => c.ring,
      Link.offline || Link.denied || Link.disconnected => c.destructiveFill,
    };
    return FadeTransition(
      opacity: Tween(begin: 1.0, end: 0.35).animate(CurvedAnimation(parent: _blink, curve: Curves.easeInOut)),
      child: Container(
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
    );
  }
}
