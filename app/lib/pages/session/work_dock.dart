// 輸入卡上方的工作小卡（styles.css 的 .chat-tasks、.tasks-head）：任務進度（點了展開每一項），收合成一行時一併寫派出去的工作。
// 正在執行的動作寫在對話最後那一行，不在這裡。寫什麼由 logic/work_dock.dart 的 workDockOf 算。
// - 接在輸入卡上（[WorkDock.floats] 為假）：上面兩角圓、下緣直接接在輸入卡上（輸入卡上面兩角跟著變直角，見 composer.dart
//   的 flatTop），寬度跟輸入卡一樣，底色是 surface；像素寵物改蹲在它上緣（[WorkDock.pet]）。
// - 下面不是輸入卡時（對話與終端上下分開、輸入卡上面有提示）：浮成一張完整的卡（頁面底色、浮起的陰影），離下面 8。
// 數字照網頁端：跟著介面大小的（calc(N * var(--u))）照觸控的數寫，固定的 CSS 像素在滑鼠操作時乘 desktopPx。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../logic/transcript.dart' show Task;
import '../../logic/work_dock.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TouchHitPad, mix;
import '../../ui/icon.dart';
import '../../ui/title_tip.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';

/// 一列的高（`min-height: calc(34 * var(--u))`）。
const _row = 34 * 13 / 14;

class WorkDock extends StatefulWidget {
  const WorkDock({
    super.key,
    required this.data,
    this.floats = false,
    this.pet,
    this.dispatch,
    this.collapsed,
    this.onCollapsedChanged,
    this.onOpenSubagents,
  });

  final WorkDockData data;

  /// 浮成一張完整的卡（下面不是輸入卡）。
  final bool floats;

  /// 像素寵物蹲在上緣時跟著的位置（右上角）；不蹲時是 null。
  final LayerLink? pet;

  /// 下方「派出去的任务／顺便问／子代理」的計數摘要，收合為單行時合併呈現。
  final WorkDockDispatchSummary? dispatch;

  /// 外部控制的單行收合狀態（由 SessionScreen 維護並於統籌兩分頁共用）；省略時手機預設收合、電腦預設展開。
  final bool? collapsed;

  /// 使用者點擊展開或收合為單行時通知外部更新狀態。
  final ValueChanged<bool>? onCollapsedChanged;

  /// 點擊單行狀態條「子代理 n」徽章時的回呼（展開工作區並直接展開子代理清單，縮短操作步驟）。
  final VoidCallback? onOpenSubagents;

  @override
  State<WorkDock> createState() => _WorkDockState();
}

class _WorkDockState extends State<WorkDock> {
  /// 展開任務清單。
  var _open = false;

  /// 未由外部控制時的本機收合狀態（null 表示照螢幕寬度預設：手機收合、電腦展開）。
  bool? _localCollapsed;

  /// 上一次看到的軟鍵盤高度：鍵盤從 0 彈起時自動收折已展開的任務清單與多列狀態。
  var _lastKeyboard = 0.0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    if (keyboard > 0 && _lastKeyboard == 0 && UiScale.mobileOf(context)) {
      final multiRow = canCollapseWorkDock(widget.data, dispatch: widget.dispatch);
      final currentlyCollapsed = multiRow && (widget.collapsed ?? (_localCollapsed ?? true));
      if (_open || (multiRow && !currentlyCollapsed)) {
        _open = false;
        if (multiRow && !currentlyCollapsed) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _setCollapsed(true, multiRow: multiRow);
          });
        }
      }
    }
    _lastKeyboard = keyboard;
  }

  @override
  void didUpdateWidget(covariant WorkDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.collapsed == true && oldWidget.collapsed != true) {
      _open = false;
    }
  }

  void _setCollapsed(bool next, {required bool multiRow}) {
    if (next) {
      _open = false;
    }
    if (!multiRow) {
      if (next) setState(() {});
      return;
    }
    if (widget.onCollapsedChanged != null) {
      if (next) setState(() {});
      widget.onCollapsedChanged!(next);
    } else {
      setState(() => _localCollapsed = next);
    }
  }

  void _toggleOpen() => setState(() => _open = !_open);

  Widget _collapseButton(TapColors c, double px, {required bool dark, required bool touch, required bool multiRow}) =>
      _WorkDockCollapseButton(
        colors: c,
        px: px,
        dark: dark,
        touch: touch,
        onTap: () => _setCollapsed(true, multiRow: multiRow),
      );

  TextStyle _badgeTextStyle(Color fg) => TapText.sans(
    10.5,
    height: 10.5 * 1.35,
    weight: FontWeight.w500,
    color: fg,
  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

  double _measureBadgeWidth(
    String text, {
    required TextStyle style,
    required TextScaler textScaler,
    required TextDirection textDirection,
    required double px,
  }) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: textDirection,
      textScaler: textScaler,
    )..layout();
    final width = painter.width;
    painter.dispose();
    // 向上取整並加上 1px 餘裕，避免次像素進位與不同字體量測差異在窄屏觸發微幅溢位。
    return width.ceilToDouble() + 12 * px + 1.0;
  }

  List<WorkDockBadge> _fitBadges(
    BuildContext context,
    List<WorkDockBadge> badges, {
    required double budget,
    required double px,
  }) {
    if (badges.isEmpty || budget <= 0) return const [];
    final baseStyle = DefaultTextStyle.of(context).style.merge(_badgeTextStyle(const Color(0xFF000000)));
    final textScaler = MediaQuery.textScalerOf(context);
    final textDirection = Directionality.of(context);
    final gap = 4 * px;
    final widths = [
      for (final badge in badges)
        _measureBadgeWidth(badge.text, style: baseStyle, textScaler: textScaler, textDirection: textDirection, px: px),
    ];
    final totalAll = widths.fold<double>(0, (sum, w) => sum + w) + gap * (widths.length - 1);
    if (totalAll <= budget) return badges;

    // 依序保留盡可能多的前端徽章，其餘摺疊為單顆緊湊「+N」徽章，確保左側主文字保有保底可讀寬度且不溢位。
    var prefixWidth = 0.0;
    var bestCount = -1;
    for (var keep = 0; keep < badges.length; keep++) {
      if (keep > 0) prefixWidth += (keep == 1 ? 0 : gap) + widths[keep - 1];
      final hidden = badges.length - keep;
      final overflowWidth = _measureBadgeWidth(
        '+$hidden',
        style: baseStyle,
        textScaler: textScaler,
        textDirection: textDirection,
        px: px,
      );
      final needed = keep == 0 ? overflowWidth : prefixWidth + gap + overflowWidth;
      if (needed <= budget) {
        bestCount = keep;
      } else {
        break;
      }
    }
    if (bestCount < 0) return const [];
    return [...badges.take(bestCount), (text: '+${badges.length - bestCount}', done: false, accent: false)];
  }

  Widget _badgeChip(
    WorkDockBadge badge,
    TapColors c,
    double px, {
    required bool dark,
    required bool touch,
    VoidCallback? onTap,
  }) {
    final Color bg;
    final Color fg;
    if (badge.done) {
      bg = mix(c.success, dark ? 0.16 : 0.11, c.surface, space: MixSpace.oklab);
      fg = c.success;
    } else if (badge.accent) {
      bg = mix(c.brand, dark ? 0.16 : 0.10, c.surface, space: MixSpace.oklab);
      fg = c.brand;
    } else {
      bg = c.muted;
      fg = c.fg2;
    }
    final chip = Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * px, vertical: 2 * px),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: Text(badge.text, maxLines: 1, softWrap: false, style: _badgeTextStyle(fg)),
    );
    if (onTap == null) return chip;
    return TouchHitPad(
      enabled: touch,
      minWidth: 36,
      minHeight: 34,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusPill,
        unit: px,
        child: Semantics(
          container: true,
          button: true,
          label: badge.text,
          excludeSemantics: true,
          onTap: onTap,
          child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: chip),
        ),
      ),
    );
  }

  VoidCallback? _badgeTapFor(WorkDockBadge badge, {required bool multiRow}) {
    if (badge.text.startsWith('任务')) {
      return () {
        setState(() => _open = true);
        _setCollapsed(false, multiRow: multiRow);
      };
    }
    if (badge.text.startsWith('子代理')) {
      return () {
        _setCollapsed(false, multiRow: multiRow);
        widget.onOpenSubagents?.call();
      };
    }
    if (badge.text.startsWith('+')) {
      return () => _setCollapsed(false, multiRow: multiRow);
    }
    return null;
  }

  Widget _collapsedRow(
    BuildContext context,
    WorkDockData data,
    TapColors c,
    double px, {
    required bool dark,
    required bool touch,
    required bool multiRow,
  }) {
    final summary = summarizeWorkDock(data, dispatch: widget.dispatch);
    final leadingIcon = TapIconView(TapIcon.listChecks, size: 14 * px, color: c.fg2);
    final primary = Text(
      summary.primaryText,
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
      style: TapText.sans(
        11.6071,
        height: 11.6071 * 1.45,
        weight: FontWeight.w500,
        color: c.fg2,
      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
    );
    return Container(
      constraints: const BoxConstraints(minHeight: _row),
      padding: EdgeInsets.symmetric(horizontal: 12 * px),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final List<WorkDockBadge> visibleBadges;
          if (summary.badges.isEmpty || !constraints.maxWidth.isFinite) {
            visibleBadges = summary.badges;
          } else {
            // 固定區塊：前導圖示 14 + 間距 8 + 尾端箭頭間距 6 + 箭頭 13 = 41 * px。
            final fixed = 41 * px;
            final inner = math.max(0.0, constraints.maxWidth - fixed);
            // 左側主文字至少保底 84 * px（窄到極限時佔四成），避免多徽章擠成 0px。
            final minPrimary = math.min(84 * px, inner * 0.42);
            final badgeBudget = math.max(0.0, inner - minPrimary - 6 * px);
            visibleBadges = _fitBadges(context, summary.badges, budget: badgeBudget, px: px);
          }
          return Row(
            children: [
              Expanded(
                child: FocusTap(
                  key: const ValueKey('work-dock-collapsed'),
                  onTap: () => _setCollapsed(false, multiRow: multiRow),
                  child: Semantics(
                    container: true,
                    button: true,
                    expanded: false,
                    label: summary.semanticsLabel,
                    excludeSemantics: true,
                    onTap: () => _setCollapsed(false, multiRow: multiRow),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _setCollapsed(false, multiRow: multiRow),
                      child: Container(
                        constraints: const BoxConstraints(minHeight: _row),
                        alignment: Alignment.centerLeft,
                        child: Row(
                          children: [
                            leadingIcon,
                            SizedBox(width: 8 * px),
                            Expanded(child: primary),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (visibleBadges.isNotEmpty) ...[
                SizedBox(width: 6 * px),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4 * px,
                  children: [
                    for (final badge in visibleBadges)
                      _badgeChip(
                        badge,
                        c,
                        px,
                        dark: dark,
                        touch: touch,
                        onTap: _badgeTapFor(badge, multiRow: multiRow),
                      ),
                  ],
                ),
              ],
              SizedBox(width: 6 * px),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _setCollapsed(false, multiRow: multiRow),
                child: TapIconView(TapIcon.chevronUp, size: 13 * px, color: c.mutedFg),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final dark = TapTheme.of(context).dark;
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final data = widget.data;
    final tasks = data.tasks;
    final multiRow = canCollapseWorkDock(data, dispatch: widget.dispatch);
    final canCollapse = multiRow || _open;
    final desiredCollapsed = widget.collapsed ?? (_localCollapsed ?? UiScale.mobileOf(context));
    final collapsed = multiRow && desiredCollapsed;
    // 展開的任務清單按剩餘可視高限高（鍵盤彈起時不爆屏），最高不超過三成畫面高。
    final media = MediaQuery.of(context);
    final avail = math.max(0.0, media.size.height - media.viewInsets.bottom - media.viewPadding.top);
    final tall = math.max(72.0, math.min(avail * 0.28, media.size.height * 0.3));
    final rows = <Widget>[];
    if (collapsed) {
      rows.add(_collapsedRow(context, data, c, px, dark: dark, touch: touch, multiRow: multiRow));
    } else {
      if (tasks.isNotEmpty) {
        final done = tasks.where((task) => task.status == 'completed').length;
        final current = tasks.where((task) => task.status == 'in_progress').firstOrNull;
        final head = TapText.sans(11.6071, height: 11.6071 * 1.5, color: c.fg2);
        rows.add(
          Container(
            constraints: const BoxConstraints(minHeight: _row),
            padding: EdgeInsets.only(left: 12 * px, right: canCollapse ? 0 : 12 * px),
            child: Row(
              children: [
                Expanded(
                  child: FocusTap(
                    onTap: _toggleOpen,
                    child: Semantics(
                      container: true,
                      button: true,
                      expanded: _open,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _toggleOpen,
                        child: Container(
                          constraints: const BoxConstraints(minHeight: _row),
                          alignment: Alignment.centerLeft,
                          child: Row(
                            children: [
                              TapIconView(TapIcon.listChecks, size: 15 * px, color: c.fg2),
                              SizedBox(width: 8 * px),
                              Text(
                                '任务 $done/${tasks.length}',
                                style: head.copyWith(
                                  color: c.fg,
                                  fontWeight: tapWeight(FontWeight.w600),
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              ),
                              SizedBox(width: 6 * px),
                              SizedBox(
                                width: 30 * px,
                                height: 4 * px,
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      ColoredBox(color: c.muted),
                                      FractionallySizedBox(
                                        alignment: Alignment.centerLeft,
                                        widthFactor: (done / tasks.length).clamp(0.0, 1.0),
                                        child: ColoredBox(color: done == tasks.length ? c.success : c.brand),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              if (current != null) ...[
                                SizedBox(width: 8 * px),
                                Expanded(
                                  child: Text(
                                    current.subject,
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: head.copyWith(color: c.mutedFg),
                                  ),
                                ),
                              ] else
                                const Spacer(),
                              SizedBox(width: 8 * px),
                              // 收著時箭頭朝上（轉 -90 度），展開時朝下（90 度）。
                              AnimatedRotation(
                                turns: _open ? 0.25 : -0.25,
                                duration: TapMotion.fast,
                                curve: tapEase,
                                child: TapIconView(TapIcon.chevronRight, size: 12 * px, stroke: 2, color: c.fg2),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (canCollapse) _collapseButton(c, px, dark: dark, touch: touch, multiRow: multiRow),
              ],
            ),
          ),
        );
        if (_open) {
          rows.add(
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: tall),
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(12 * px, 0, 12 * px, 10 * px),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 4 * px,
                  children: [for (final task in tasks) _TaskRow(task: task)],
                ),
              ),
            ),
          );
        }
      }
    }
    if (rows.isEmpty) return const SizedBox.shrink();
    final radius = widget.floats ? TapSizes.radiusLg * px : TapSizes.radiusLg * 14 / 12 * px;
    final cardBg = widget.floats ? c.panelBg : c.surface;
    // 與下方輸入卡接合處維持同一中性 borderStrong（自訂 --composer-border 的主題沿用其值），避免上下邊框割裂。
    final borderColor = c.composerBorder == c.border ? c.borderStrong : c.composerBorder;
    final side = BorderSide(color: borderColor, width: px);
    Widget card = Container(
      decoration: BoxDecoration(
        color: cardBg,
        // 接在輸入卡上：下緣沒有框（中間那一條線就是輸入卡的上緣），下面兩角是直角。
        border: widget.floats ? Border.fromBorderSide(side) : Border(top: side, left: side, right: side),
        borderRadius: widget.floats
            ? BorderRadius.circular(radius)
            : BorderRadius.vertical(top: Radius.circular(radius)),
        boxShadow: widget.floats ? TapTheme.of(context).shadows.shadowFloat : null,
      ).withInset(widget.floats ? TapTheme.of(context).shadows.floatInset : const []),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: rows),
    );
    if (widget.pet case final link?) {
      card = Stack(
        clipBehavior: Clip.none,
        children: [
          card,
          // 像素寵物蹲在小卡的右上角（`.tasks-perch`，跟輸入卡上的一樣靠右）。
          Positioned(
            top: 0,
            right: 0,
            child: CompositedTransformTarget(link: link, child: const SizedBox.shrink()),
          ),
        ],
      );
    }
    return widget.floats
        ? Padding(
            padding: EdgeInsets.only(bottom: 8 * px),
            child: card,
          )
        : card;
  }
}

/// 任務清單的一項（`.chat-tasks li`）：做完的打勾、字淡一點加刪除線；在做的圖示是強調色、字深一點；跳過的（agy 的
/// `skipped`）是減號、字淡一點；失敗的（`failed`）是叉、圖示用警示色。
class _TaskRow extends StatelessWidget {
  const _TaskRow({required this.task});

  final Task task;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final completed = task.status == 'completed';
    final working = task.status == 'in_progress';
    final skipped = task.status == 'skipped';
    final failed = task.status == 'failed';
    final icon = completed
        ? TapIcon.circleCheck
        : working
        ? TapIcon.circleDot
        : skipped
        ? TapIcon.circleMinus
        : failed
        ? TapIcon.circleX
        : TapIcon.circle;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.only(top: 3 * px),
          child: TapIconView(
            icon,
            size: 14 * px,
            color: working
                ? c.brand
                : failed
                ? c.destructive
                : c.mutedFg,
          ),
        ),
        SizedBox(width: 8 * px),
        Expanded(
          child: Text(
            task.subject,
            style: TapText.sans(
              11.6071,
              height: 11.6071 * 1.5,
              color: completed || skipped
                  ? c.mutedFg
                  : working
                  ? c.fg
                  : c.fg2,
            ).copyWith(decoration: completed ? TextDecoration.lineThrough : null, decorationColor: c.mutedFg),
          ),
        ),
      ],
    );
  }
}

/// 展開態工作小卡第一列右側的「收起为单行」按鈕：視覺維持 26×26 小方塊並靠右距邊 12*px，
/// 將該列右側內距 12*px、左側間距 6*px 與列高一併納進點擊熱區（觸控端 44×34px、桌面端等比縮放為 44×34 畫面像素），
/// 補齊滑過／按下回饋、手型游標與延遲文字提示。
class _WorkDockCollapseButton extends StatefulWidget {
  const _WorkDockCollapseButton({
    required this.colors,
    required this.px,
    required this.dark,
    required this.touch,
    required this.onTap,
  });

  final TapColors colors;
  final double px;
  final bool dark;
  final bool touch;
  final VoidCallback onTap;

  @override
  State<_WorkDockCollapseButton> createState() => _WorkDockCollapseButtonState();
}

class _WorkDockCollapseButtonState extends State<_WorkDockCollapseButton> {
  var _hover = false;
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    final px = widget.px;
    final radius = TapSizes.radiusSm * px;
    final active = _down || (!widget.touch && _hover);
    final bg = active ? c.muted : mix(c.fg, widget.dark ? 0.08 : 0.05, c.surface, space: MixSpace.oklab);
    final fg = active ? c.fg : c.mutedFg;
    return Semantics(
      container: true,
      button: true,
      expanded: true,
      label: '收起为单行',
      excludeSemantics: true,
      onTap: widget.onTap,
      child: TitleTip(
        message: '收起为单行',
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) {
            if (!widget.touch && !_hover) setState(() => _hover = true);
          },
          onExit: (_) {
            if (_hover) setState(() => _hover = false);
          },
          child: GestureDetector(
            key: const ValueKey('work-dock-collapse-button'),
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            onTapDown: (_) {
              if (!_down) setState(() => _down = true);
            },
            onTapUp: (_) {
              if (_down) setState(() => _down = false);
            },
            onTapCancel: () {
              if (_down) setState(() => _down = false);
            },
            child: Container(
              constraints: BoxConstraints(minHeight: widget.touch ? 34 * px : _row),
              padding: EdgeInsets.fromLTRB(6 * px, 0, 12 * px, 0),
              alignment: Alignment.center,
              child: FocusTap(
                radius: radius,
                onTap: widget.onTap,
                child: Container(
                  width: 26 * px,
                  height: 26 * px,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(radius)),
                  child: TapIconView(TapIcon.chevronsDownUp, size: 13 * px, color: fg),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
