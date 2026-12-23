// 輸入卡上方的工作小卡（web/src/Conversation.tsx 的 WorkDock、LiveTool、ToolTime 與 styles.css 的 .chat-tasks、.work-now、
// .work-now-full、.tasks-head、.live-tool）：這一輪最新的命令（還在跑時轉圈、寫跑了多久，點了展開完整的命令）、想好的下一步
// （Codex 思考的標題），有任務清單時加上任務進度（點了展開每一項）。寫什麼由 logic/work_dock.dart 的 workDockOf 算。
// - 接在輸入卡上（[WorkDock.floats] 為假）：上面兩角圓、下緣直接接在輸入卡上（輸入卡上面兩角跟著變直角，見 composer.dart
//   的 flatTop），寬度跟輸入卡一樣，底色是 surface；像素寵物改蹲在它上緣（[WorkDock.pet]）。
// - 下面不是輸入卡時（對話與終端上下分開、輸入卡上面有提示）：浮成一張完整的卡（頁面底色、浮起的陰影），離下面 8。
// 數字照網頁端：跟著介面大小的（calc(N * var(--u))）照觸控的數寫，固定的 CSS 像素在滑鼠操作時乘 desktopPx。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/rendering.dart' show OverflowBoxFit;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../logic/transcript.dart' show Task, duration, toolLabel;
import '../../logic/work_dock.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, TouchHitPad, mix;
import '../../ui/icon.dart';
import '../../ui/shell_text.dart';
import '../../ui/title_tip.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';

/// 工具的圖示（web/src/Conversation.tsx 的 ICONS、iconFor）：對話裡的步驟與這張小卡共用。
TapIcon toolIconFor(String name) => switch (name) {
  'Read' => TapIcon.fileText,
  'Edit' || 'MultiEdit' || 'Write' || 'NotebookEdit' => TapIcon.filePen,
  'Bash' || 'BashOutput' => TapIcon.squareTerminal,
  'Grep' || 'WebSearch' => TapIcon.search,
  'Glob' => TapIcon.folderSearch,
  'WebFetch' => TapIcon.globe,
  'Agent' || 'Task' => TapIcon.bot,
  'Skill' => TapIcon.sparkles,
  _ => name.startsWith('mcp__') ? TapIcon.puzzle : TapIcon.wrench,
};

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
    this.workingSince,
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

  /// 單一計時起點（毫秒）；當前工具無獨立 `at` 時在手機收合狀態條顯示本輪耗時。
  final int? workingSince;

  /// 點擊單行狀態條「子代理 n」徽章時的回呼（展開工作區並直接展開子代理清單，縮短操作步驟）。
  final VoidCallback? onOpenSubagents;

  @override
  State<WorkDock> createState() => _WorkDockState();
}

class _WorkDockState extends State<WorkDock> {
  /// 展開完整的命令。
  var _full = false;

  /// 展開任務清單。
  var _open = false;

  /// 未由外部控制時的本機收合狀態（null 表示照螢幕寬度預設：手機收合、電腦展開）。
  bool? _localCollapsed;

  /// 上一次看到的軟鍵盤高度：鍵盤從 0 彈起時自動收折已展開的命令、任務清單與多列狀態。
  var _lastKeyboard = 0.0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    if (keyboard > 0 && _lastKeyboard == 0 && UiScale.mobileOf(context)) {
      final multiRow = canCollapseWorkDock(widget.data, dispatch: widget.dispatch);
      final currentlyCollapsed = multiRow && (widget.collapsed ?? (_localCollapsed ?? true));
      if (_full || _open || (multiRow && !currentlyCollapsed)) {
        _full = false;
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
      _full = false;
      _open = false;
    }
  }

  void _setCollapsed(bool next, {required bool multiRow}) {
    if (next) {
      _full = false;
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

  void _toggleFull() => setState(() => _full = !_full);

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
    final thought = data.thought;
    final tool = data.tool;
    final summary = summarizeWorkDock(data, dispatch: widget.dispatch);
    final since = (data.running || thought != null) ? (tool?.at ?? widget.workingSince) : null;
    final Widget leadingIcon;
    if (thought != null) {
      leadingIcon = TapIconView(TapIcon.brain, size: 14 * px, color: c.brand);
    } else if (tool != null && data.running) {
      leadingIcon = Spinner(size: 14 * px, color: c.brand);
    } else if (tool != null) {
      leadingIcon = TapIconView(toolIconFor(tool.name), size: 14 * px, color: c.mutedFg);
    } else {
      leadingIcon = TapIconView(TapIcon.listChecks, size: 14 * px, color: c.fg2);
    }
    final Widget primary;
    if (thought != null) {
      primary = LiveTool(name: 'Thinking', summary: thought, done: false, plain: true);
    } else if (tool != null) {
      final description = tool.description;
      final plain = description != null && description.isNotEmpty;
      primary = LiveTool(
        name: tool.name,
        summary: plain ? description : tool.summary,
        done: !data.running,
        plain: plain,
      );
    } else {
      primary = Text(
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
    }
    return Container(
      constraints: const BoxConstraints(minHeight: _row),
      padding: EdgeInsets.symmetric(horizontal: 12 * px),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final List<WorkDockBadge> visibleBadges;
          if (summary.badges.isEmpty || !constraints.maxWidth.isFinite) {
            visibleBadges = summary.badges;
          } else {
            // 固定區塊：前導圖示 14 + 間距 8 + 尾端箭頭間距 6 + 箭頭 13 = 41 * px；有計時器時預留 ~42 * px。
            final fixed = 41 * px + (since != null ? 42 * px : 0);
            final inner = math.max(0.0, constraints.maxWidth - fixed);
            // 左側主步驟文字至少保底 84 * px（窄到極限時佔四成），避免多徽章擠成 0px。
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
                            if (since != null) ToolTime(since: since, gap: 6 * px),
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
    final tool = data.tool;
    final thought = data.thought;
    final tasks = data.tasks;
    final multiRow = canCollapseWorkDock(data, dispatch: widget.dispatch);
    final canCollapse = multiRow || _full || _open;
    final desiredCollapsed = widget.collapsed ?? (_localCollapsed ?? UiScale.mobileOf(context));
    final collapsed = multiRow && desiredCollapsed;
    // 展開的命令與任務清單按剩餘可視高限高（鍵盤彈起時不爆屏），最高不超過三成畫面高。
    final media = MediaQuery.of(context);
    final avail = math.max(0.0, media.size.height - media.viewInsets.bottom - media.viewPadding.top);
    final tall = math.max(72.0, math.min(avail * 0.28, media.size.height * 0.3));
    final rows = <Widget>[];
    Widget line(List<Widget> children, {bool hasCollapse = false}) => Container(
      constraints: const BoxConstraints(minHeight: _row),
      padding: EdgeInsets.only(left: 12 * px, right: hasCollapse ? 0 : 12 * px),
      child: Row(children: children),
    );
    if (collapsed) {
      rows.add(_collapsedRow(context, data, c, px, dark: dark, touch: touch, multiRow: multiRow));
    } else {
      final showCollapseOnFirst = canCollapse;
      if (thought != null) {
        // 想好下一步、還沒動手：大腦的圖示是強調色（`.work-now.is-running`），寫「思考 <標題>」。
        rows.add(
          line([
            Expanded(
              child: Semantics(
                container: true,
                child: Row(
                  children: [
                    TapIconView(TapIcon.brain, size: 14 * px, color: c.brand),
                    SizedBox(width: 8 * px),
                    Expanded(
                      child: LiveTool(name: 'Thinking', summary: thought, done: false, plain: true),
                    ),
                  ],
                ),
              ),
            ),
            if (showCollapseOnFirst) _collapseButton(c, px, dark: dark, touch: touch, multiRow: multiRow),
          ], hasCollapse: showCollapseOnFirst),
        );
      } else if (tool != null) {
        final running = data.running;
        final description = tool.description;
        final plain = description != null && description.isNotEmpty;
        // 一列是一顆按鈕：點了展開完整的命令（跟對話裡展開的步驟一樣照 shell 語法上色）；
        // 右側「收起为单行」獨立成同列按鈕，點擊與焦點互不干擾。
        rows.add(
          Container(
            constraints: const BoxConstraints(minHeight: _row),
            padding: EdgeInsets.only(left: 12 * px, right: showCollapseOnFirst ? 0 : 12 * px),
            child: Row(
              children: [
                Expanded(
                  child: FocusTap(
                    onTap: _toggleFull,
                    child: Semantics(
                      container: true,
                      button: true,
                      expanded: _full,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _toggleFull,
                        child: Container(
                          constraints: const BoxConstraints(minHeight: _row),
                          alignment: Alignment.centerLeft,
                          child: Row(
                            children: [
                              if (running)
                                Spinner(size: 14 * px, color: c.brand)
                              else
                                TapIconView(toolIconFor(tool.name), size: 14 * px, color: c.mutedFg),
                              SizedBox(width: 8 * px),
                              Expanded(
                                // 有 CLI 寫的說明就寫它（跟終端一樣），點開看完整的命令。
                                child: LiveTool(
                                  name: tool.name,
                                  summary: description ?? tool.summary,
                                  done: !running,
                                  plain: plain,
                                ),
                              ),
                              if (running && tool.at != null) ToolTime(since: tool.at!, gap: 8 * px),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (showCollapseOnFirst) _collapseButton(c, px, dark: dark, touch: touch, multiRow: multiRow),
              ],
            ),
          ),
        );
        if (_full) {
          final detail = tool.detail;
          final text = detail != null && detail.isNotEmpty ? detail : tool.summary;
          rows.add(
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: tall),
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(34 * px, 0, 12 * px, 10 * px),
                child: SelectionArea(
                  child: Text.rich(
                    TextSpan(children: tool.name == 'Bash' ? shellSpans(text, c) : [TextSpan(text: text)]),
                    style: TapText.mono(10.6786, height: 10.6786 * 1.55, color: c.fg2),
                  ),
                ),
              ),
            ),
          );
        }
      }
      if (tasks.isNotEmpty) {
        final done = tasks.where((task) => task.status == 'completed').length;
        final current = tasks.where((task) => task.status == 'in_progress').firstOrNull;
        final head = TapText.sans(11.6071, height: 11.6071 * 1.5, color: c.fg2);
        final collapseHere = rows.isEmpty && showCollapseOnFirst;
        rows.add(
          Container(
            // 命令與任務在同一張卡裡：中間一條細線（`.work-now ~ .tasks-head`）。
            decoration: rows.isEmpty
                ? null
                : BoxDecoration(
                    border: Border(
                      top: BorderSide(color: c.border, width: px),
                    ),
                  ),
            constraints: const BoxConstraints(minHeight: _row),
            padding: EdgeInsets.only(left: 12 * px, right: collapseHere ? 0 : 12 * px),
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
                if (collapseHere) _collapseButton(c, px, dark: dark, touch: touch, multiRow: multiRow),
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
    final active = thought != null || (tool != null && data.running);
    final radius = widget.floats ? TapSizes.radiusLg * px : TapSizes.radiusLg * 14 / 12 * px;
    final baseBg = widget.floats ? c.panelBg : c.surface;
    final cardBg = active ? mix(c.brand, dark ? 0.08 : 0.04, baseBg, space: MixSpace.oklab) : baseBg;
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

/// 命令放不下時開頭、末尾各停多久（毫秒），中間每秒捲多少像素（網頁端的 MARQUEE）。
const _marquee = (start: 1200, end: 1500, speed: 40);

/// 這一輪最新的命令那一行的字（`.live-tool`）：工具的動詞，接著 CLI 寫的說明（一般的字）或命令（等寬、小一點，Bash 照
/// shell 語法上色）。放不下時從開頭慢慢捲到末尾，停一下就跳回開頭再捲，看得到整個命令；換了命令從頭開始；系統要求減少
/// 動態效果時不捲，照舊截斷。命令跑完、下一個還沒開始時（[done]）淡一點。
class LiveTool extends StatefulWidget {
  const LiveTool({super.key, required this.name, required this.summary, required this.done, this.plain = false});

  final String name;
  final String summary;
  final bool done;

  /// summary 是一句話（CLI 寫的說明），不是命令：用一般的字，不照 shell 上色。
  final bool plain;

  @override
  State<LiveTool> createState() => _LiveToolState();
}

class _LiveToolState extends State<LiveTool> with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);

  /// 放不下的寬（捲多遠）；0 是不捲。
  var _shift = 0.0;

  /// 這一次開始捲時在一圈的哪裡（0–1）與開始之後過了多久：寬度變了重算時從現在的位置接著捲，換了命令才歸零。
  var _phase = 0.0;
  var _elapsed = Duration.zero;
  var _command = '';
  final _offset = ValueNotifier<double>(0);

  @override
  void dispose() {
    _ticker.dispose();
    _offset.dispose();
    super.dispose();
  }

  /// 捲一圈多久（毫秒）：開頭停、照長度捲、末尾停。
  static double _totalOf(double shift) => _marquee.start + shift / _marquee.speed * 1000 + _marquee.end;

  /// 現在在一圈的哪裡（0–1）。
  double get _at {
    if (_shift <= 0) return 0;
    final total = _totalOf(_shift);
    return ((_phase * total + _elapsed.inMicroseconds / 1000) % total) / total;
  }

  void _tick(Duration elapsed) {
    _elapsed = elapsed;
    final total = _totalOf(_shift);
    final at = _at * total;
    final travel = total - _marquee.start - _marquee.end;
    _offset.value = at <= _marquee.start
        ? 0
        : at >= _marquee.start + travel
        ? _shift
        : _shift * (at - _marquee.start) / travel;
  }

  /// 排版時量好放不下多少：要不要捲、捲多遠變了才換（換的動作等這一格畫完再做）。
  void _measured(double shift, bool still) {
    final command = '${widget.name}:${widget.summary}';
    final next = shift > 4 && !still ? shift : 0.0;
    final changed = command != _command;
    if (!changed && next == _shift) return;
    _phase = changed ? 0 : _at;
    _command = command;
    _shift = next;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_ticker.isActive) _ticker.stop();
      _elapsed = Duration.zero;
      if (_shift > 0) {
        _tick(Duration.zero);
        _ticker.start();
      } else {
        _offset.value = 0;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final base = TapText.sans(11.6071, height: 11.6071 * 1.45, color: c.fg2);
    // 命令是等寬的字、小一點（`.live-tool .mono` 是 0.94em）。
    final mono = TapText.mono(11.6071 * 0.94, color: c.fg2);
    final span = TextSpan(
      style: base,
      children: [
        TextSpan(text: '${toolLabel(widget.name)} '),
        if (widget.plain)
          TextSpan(text: widget.summary)
        else
          TextSpan(
            style: mono,
            children: widget.name == 'Bash' ? shellSpans(widget.summary, c) : [TextSpan(text: widget.summary)],
          ),
      ],
    );
    final still = MediaQuery.disableAnimationsOf(context);
    final text = LayoutBuilder(
      builder: (context, box) {
        final painter = TextPainter(
          text: span,
          textDirection: TextDirection.ltr,
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        )..layout();
        final width = painter.width;
        painter.dispose();
        final shift = box.maxWidth.isFinite ? math.max(0.0, (width - box.maxWidth).ceilToDouble()) : 0.0;
        _measured(shift, still);
        if (shift <= 4 || still) {
          return Text.rich(span, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis);
        }
        return ClipRect(
          child: ValueListenableBuilder<double>(
            valueListenable: _offset,
            builder: (context, offset, child) => Transform.translate(offset: Offset(-offset, 0), child: child),
            child: OverflowBox(
              alignment: Alignment.centerLeft,
              minWidth: 0,
              maxWidth: double.infinity,
              // 工作卡的列沒有高度上限；只放寬文字的寬度，高度跟著文字，避免跑馬燈把對話區撐成無限高。
              fit: OverflowBoxFit.deferToChild,
              child: Text.rich(span, maxLines: 1, softWrap: false),
            ),
          ),
        );
      },
    );
    return widget.done ? Opacity(opacity: 0.6, child: text) : text;
  }
}

/// 正在跑的命令跑了多久（超過 3 秒才寫出來，每秒更新）：留固定的寬度靠右（`min-width: 5.5ch`），數字多一位時命令那一格
/// 不變窄。[gap] 是跟前面的間距（沒寫出來時不佔位置）。
class ToolTime extends StatefulWidget {
  const ToolTime({super.key, required this.since, this.gap = 8});

  final int since;
  final double gap;

  @override
  State<ToolTime> createState() => _ToolTimeState();
}

class _ToolTimeState extends State<ToolTime> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final spent = clock.now().millisecondsSinceEpoch - widget.since;
    if (spent < 3000) return const SizedBox.shrink();
    final style = TapText.sans(11.1429, color: c.mutedFg).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final zero = TextPainter(
      text: TextSpan(text: '0', style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final ch = zero.width;
    zero.dispose();
    return Padding(
      padding: EdgeInsets.only(left: widget.gap),
      child: ConstrainedBox(
        constraints: BoxConstraints(minWidth: 5.5 * ch),
        child: Text(duration(spent), textAlign: TextAlign.right, style: style),
      ),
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
