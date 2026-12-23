// 子代理的狀態（subagents.css 的 `.subagent-state`）：對話裡的子代理卡片、子代理的過程上面那一行共用。進行中是品牌色
// 的字、14% 的品牌色底，前面一個會呼吸的點；完成是 --muted 底、--muted-fg 的字；中断是 14% 的警告色底、警告色混
// 七成前景色的字。內距上下 1、左右 7，字 11（觸控縮放後 10.2143）、500、行高 1.55，膠囊形。
import 'package:flutter/widgets.dart';

import '../../logic/subagents.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/theme_part.dart';

class SubagentStatePill extends StatelessWidget {
  const SubagentStatePill({super.key, required this.state});

  final SubagentState state;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final (background, color) = switch (state) {
      SubagentState.running => (c.brand.withValues(alpha: 0.14), c.brand),
      SubagentState.done => (c.muted, c.mutedFg),
      SubagentState.stopped => (c.warning.withValues(alpha: 0.14), mix(c.warning, 0.7, c.fg)),
    };
    // 主題的掛勾樣式（`[data-part="badge"]`，`.subagent-state`）：底、框、圓角與字。
    return ThemePart(
      part: 'badge',
      effects: false,
      builder: (context, part) {
        final radius = BorderRadius.circular(TapSizes.radiusPill);
        final ink = part.textColor(inherited: color) ?? color;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
          decoration: part.isEmpty
              ? BoxDecoration(color: background, borderRadius: radius)
              : PartSurface(part, color: background, radius: radius, current: color).decoration(context),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 5,
            children: [
              if (state == SubagentState.running) _Pulse(color: ink),
              Text(
                PartText.text(part, subagentStateLabel[state]!),
                style: PartText.style(
                  part,
                  TapText.sans(10.2143, height: 15.8321, weight: FontWeight.w500, color: color),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 進行中那個會呼吸的點（`subagent-pulse`：1.4 秒一趟，變淡、縮小再回來）；系統要求減少動態效果時不動。
class _Pulse extends StatefulWidget {
  const _Pulse({required this.color});

  final Color color;

  @override
  State<_Pulse> createState() => _PulseState();
}

class _PulseState extends State<_Pulse> with SingleTickerProviderStateMixin {
  late final _breath = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _breath.stop();
      _breath.value = 0;
    } else if (!_breath.isAnimating) {
      _breath.repeat();
    }
  }

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _breath,
    builder: (context, child) {
      // 0 → 50% → 100%：1 → 0.35 → 1（ease-in-out）。
      final t = _breath.value;
      final k = Curves.easeInOut.transform(t < 0.5 ? t * 2 : (1 - t) * 2);
      return Opacity(
        opacity: 1 - 0.65 * k,
        child: Transform.scale(scale: 1 - 0.3 * k, child: child),
      );
    },
    child: Container(
      width: 6,
      height: 6,
      decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
    ),
  );
}
