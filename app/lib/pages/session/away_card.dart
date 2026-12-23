// 回到會話時對話上方的一條小提示（web/src/AwayCard.tsx、styles.css 的 `.away-card`）：「离开 25 分钟：完成 3 轮 · 改了
// 5 个文件 · 测试通过 · 还在工作」。淡入出現後常駐，直到點擊查看或顯式關閉，不在拖動或閱讀中途自動銷毀造成視口跳動。
// 摘要怎麼算見 logic/away.dart。
import 'package:flutter/widgets.dart';

import '../../logic/away.dart';
import '../../logic/usage.dart' show formatUsd;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TouchHitPad, mix;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';

/// 現在的狀態（摘要的最後一項）：等你確認、還在工作、等你下一步、會話已結束。
enum AwayState { asking, working, idle, ended }

/// 摘要的字：「离开 25 分钟：完成 3 轮 · 改了 5 个文件 · 测试通过 · $0.42 · 还在工作」。
/// 離開期間有待批准或報錯時補報於摘要內。
String awayText(AwaySummary summary, AwayState state, int now, {int pendingApprovals = 0, int errors = 0}) {
  final tests = summary.tests;
  final facts = [
    if (summary.turns > 0) '完成 ${summary.turns} 轮',
    if (summary.files.isNotEmpty) '改了 ${summary.files.length} 个文件',
    if (tests != null)
      tests.ok == null
          ? '测试还在跑'
          : tests.ok!
          ? '测试通过'
          : '测试没通过',
    if (errors > 0) '$errors 处报错',
    if (summary.cost > 0) formatUsd(summary.cost),
    if (pendingApprovals > 0) '$pendingApprovals 项待批准',
    switch (state) {
      AwayState.asking => pendingApprovals > 0 ? null : '在等你确认',
      AwayState.working => '还在工作',
      AwayState.ended => '会话已结束',
      AwayState.idle => '等你下一步',
    },
  ].whereType<String>().toList();
  return '离开 ${awayFor(now - summary.since)}：${facts.join(' · ')}';
}

class AwayCard extends StatefulWidget {
  const AwayCard({
    super.key,
    required this.summary,
    required this.state,
    required this.onJump,
    required this.onClose,
    this.now,
    this.pendingApprovals = 0,
    this.errors = 0,
  });

  final AwaySummary summary;
  final AwayState state;

  /// 點了：有離開的地方就捲過去（[AwaySummary.first]），不然只收起。
  final ValueChanged<String> onJump;

  /// 點擊查看或關閉鍵後收起。
  final VoidCallback onClose;

  /// 測試用的現在時刻。
  final int? now;

  /// 離開期間累積的待批准項數量。
  final int pendingApprovals;

  /// 離開期間發生的報錯次數。
  final int errors;

  @override
  State<AwayCard> createState() => _AwayCardState();
}

class _AwayCardState extends State<AwayCard> with SingleTickerProviderStateMixin {
  late final AnimationController _enter = AnimationController(vsync: this, duration: const Duration(milliseconds: 240))
    ..forward();

  @override
  void dispose() {
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final summary = widget.summary;
    final first = summary.first;
    final text = awayText(
      summary,
      widget.state,
      widget.now ?? DateTime.now().millisecondsSinceEpoch,
      pendingApprovals: widget.pendingApprovals,
      errors: widget.errors,
    );
    final still = MediaQuery.disableAnimationsOf(context);
    final touch = UiScale.touchOf(context);
    // 內距、間距與圖示是網頁端的固定像素：滑鼠操作時整個畫面放大 14/13，這幾個照 desktopPx 換回來。
    final px = touch ? 1.0 : desktopPx;
    final radius = TapSizes.radiusLg * 14 / 12 * px;
    final jump = first != null ? () => widget.onJump(first) : widget.onClose;
    final hasError = widget.errors > 0;
    final asking = widget.state == AwayState.asking || widget.pendingApprovals > 0;
    final borderColor = hasError
        ? mix(c.destructive, 0.4, c.border)
        : asking
        ? mix(c.warning, 0.4, c.border)
        : c.border;
    final leadIcon = hasError
        ? TapIcon.triangleAlert
        : asking
        ? TapIcon.circleAlert
        : TapIcon.history;
    final leadColor = hasError
        ? c.destructive
        : asking
        ? c.warning
        : c.mutedFg;
    final body = Container(
      padding: EdgeInsets.fromLTRB(12 * px, 6 * px, 6 * px, 6 * px),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: borderColor, width: px),
        borderRadius: BorderRadius.circular(radius),
        boxShadow: scaledShadows(theme.shadows.shadowFloat, px),
      ).withInset(scaledShadows(theme.shadows.floatInset, px)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: FocusTap(
              onTap: jump,
              radius: innerRadius(radius, 4 * px),
              unit: px,
              child: Semantics(
                container: true,
                button: true,
                liveRegion: true,
                label: text,
                onTap: jump,
                excludeSemantics: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: jump,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 7 * px,
                    children: [
                      TapIconView(leadIcon, size: 14 * px, color: leadColor),
                      // 完整折行呈現，不截斷半行正文或尾端狀態。
                      Flexible(
                        child: Text(
                          text,
                          style: TapText.sans(
                            11.6071,
                            height: 16.25,
                            color: c.fg2,
                          ).copyWith(leadingDistribution: TextLeadingDistribution.even),
                        ),
                      ),
                      if (first != null) TapIconView(TapIcon.chevronRight, size: 13 * px, color: c.mutedFg),
                    ],
                  ),
                ),
              ),
            ),
          ),
          SizedBox(width: 4 * px),
          TouchHitPad(
            minWidth: touch ? 38 : 0,
            minHeight: touch ? 38 : 0,
            child: FocusTap(
              onTap: widget.onClose,
              radius: TapSizes.radiusSm * 7 / 8 * px,
              unit: px,
              child: Semantics(
                container: true,
                button: true,
                label: '关闭离开摘要',
                onTap: widget.onClose,
                excludeSemantics: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onClose,
                  child: SizedBox(
                    width: 22 * px,
                    height: 22 * px,
                    child: Center(
                      child: TapIconView(TapIcon.x, size: 13 * px, color: c.mutedFg),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
    if (still) return body;
    return AnimatedBuilder(
      animation: _enter,
      child: body,
      builder: (context, child) {
        final k = tapEase.transform(_enter.value.clamp(0.0, 1.0));
        return Opacity(
          opacity: k,
          child: Transform.translate(offset: Offset(0, -6 * (1 - k)), child: child),
        );
      },
    );
  }
}
