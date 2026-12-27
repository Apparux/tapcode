// 做完了、只剩後台命令在跑時的膠囊（網頁端 web/src/Conversation.tsx 的 BackgroundPill 與 styles.css 的 .chat-live.is-background、
// .chat-background-list）：工作膠囊的位置換成「后台在跑 · 开发服务器 · 12m」，不閃、不帶品牌色；好幾個時寫「后台在跑 · … 等 2 个」。
// 點了往上展開一張小卡，一個命令一列：說明、跑了多久、命令；再點、按 Esc 或點外面收起。看不出是哪些命令（紀錄裡找不到）時
// 只寫「后台命令还在跑」，點了不展開。輸入卡上的像素寵物走過來靠著它（ui/pet.dart 的 [PetStage.backgroundKey]）。
// 數字照網頁端量的（app/tool/spec/measure.mjs 的 background 情境，手機 402×874；`OPEN=1` 展開的清單）。網頁端寫死的 CSS
// 像素（內距、間距、圖示、清單寬 420…）在滑鼠操作時乘 desktopPx（整個畫面放大 14/13 之後剛好）；字照觸控的數字寫。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/services.dart' show KeyUpEvent, LogicalKeyboardKey;
import 'package:flutter/widgets.dart';

import '../../api/models.dart' show BackgroundTask;
import '../../logic/format.dart' show backgroundText, taskLabel;
import '../../logic/transcript.dart' show duration;
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/code_tones.dart' show codeTones;
import '../../ui/controls.dart' show Spinner, TouchHitPad, mix;
import '../../ui/float_portal.dart';
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';

/// 手機的介面縮放（網頁端的 `--u`）。
const _u = 13 / 14;

class BackgroundPill extends StatefulWidget {
  const BackgroundPill({
    super.key,
    required this.tasks,
    this.maxWidth = double.infinity,
    this.paneWidth,
    this.onInspectShell,
    this.onStopShell,
    this.onStopAll,
  });

  final List<BackgroundTask> tasks;

  /// 膠囊最寬多少（`max-width: calc(100cqi - 104px)`）。
  final double maxWidth;

  /// 對話區的寬（清單寬 min(420, 對話區 − 32)）；沒給時照膠囊所在那一列。
  final double? paneWidth;

  /// 查看某個後台命令的詳細輸出或終端（傳入命令標識）。
  final void Function(String id)? onInspectShell;

  /// 停止某個後台命令（傳入命令標識）。
  final void Function(String id)? onStopShell;

  /// 停止全部後台命令。
  final VoidCallback? onStopAll;

  @override
  State<BackgroundPill> createState() => _BackgroundPillState();
}

class _BackgroundPillState extends State<BackgroundPill> {
  final _portal = FloatPortalController();
  final _group = Object();
  var _open = false;
  Timer? _clock;

  bool get _shown => _open && widget.tasks.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _tick();
  }

  @override
  void didUpdateWidget(BackgroundPill old) {
    super.didUpdateWidget(old);
    _tick();
    if (widget.tasks.isEmpty && _open) WidgetsBinding.instance.addPostFrameCallback((_) => _close());
  }

  @override
  void dispose() {
    _clock?.cancel();
    FocusManager.instance.removeEarlyKeyEventHandler(_escape);
    super.dispose();
  }

  /// 寫著跑了多久時（只有一個命令、或清單打開）每秒更新。
  void _tick() {
    final needed = widget.tasks.length == 1 || _shown;
    if (needed && _clock == null) {
      _clock = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!needed) {
      _clock?.cancel();
      _clock = null;
    }
  }

  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    _close();
    return KeyEventResult.handled;
  }

  void _toggle() {
    if (_open) {
      _close();
      return;
    }
    setState(() => _open = true);
    if (widget.tasks.isEmpty) return;
    FocusManager.instance.addEarlyKeyEventHandler(_escape);
    _portal.show();
    _tick();
  }

  void _close() {
    if (!mounted || !_open) return;
    FocusManager.instance.removeEarlyKeyEventHandler(_escape);
    if (_portal.isShowing) _portal.hide();
    setState(() => _open = false);
    _tick();
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final tasks = widget.tasks;
    final now = clock.now().millisecondsSinceEpoch;
    final text = backgroundText(tasks);
    final one = tasks.length == 1;
    final time = one ? duration(math.max(0, now - tasks.first.startedAt)) : null;
    final style = TapText.sans(12.5 * _u, height: 12.5 * _u * 1.5, weight: FontWeight.w500, color: c.fg2);
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final pill = FocusTap(
      onTap: _toggle,
      radius: TapSizes.radiusPill,
      child: Semantics(
        container: true,
        button: true,
        expanded: tasks.isNotEmpty ? _shown : null,
        label: time == null ? text : '$text $time',
        excludeSemantics: true,
        onTap: _toggle,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _toggle,
          excludeFromSemantics: true,
          child: Container(
            constraints: BoxConstraints(maxWidth: widget.maxWidth),
            padding: EdgeInsets.fromLTRB(13 * k, 7 * k, 16 * k, 7 * k),
            decoration: BoxDecoration(
              color: mix(c.brand, theme.dark ? 0.12 : 0.05, c.panelBg, space: MixSpace.oklab),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              border: Border.all(
                color: mix(c.brand, theme.dark ? 0.34 : 0.24, c.border, space: MixSpace.oklab),
                width: k,
              ),
              boxShadow: scaledShadows(theme.shadows.shadowFloat, k),
            ).withInset(scaledShadows(theme.shadows.floatInset, k)),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Spinner(size: 14 * k, color: c.brand),
                SizedBox(width: 8 * k),
                Flexible(
                  child: Text(text, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: style),
                ),
                if (time != null) ...[
                  SizedBox(width: 8 * k),
                  Container(
                    width: 3 * k,
                    height: 3 * k,
                    decoration: BoxDecoration(
                      color: mix(c.mutedFg, 0.55, const Color(0x00000000)),
                      shape: BoxShape.circle,
                    ),
                  ),
                  SizedBox(width: 8 * k),
                  Text(
                    time,
                    style: style.copyWith(
                      fontWeight: tapWeight(FontWeight.w400),
                      color: c.mutedFg,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    return FloatPortal.layoutBuilder(
      controller: _portal,
      onPop: _close,
      overlayChildBuilder: _layer,
      child: TapRegion(groupId: _group, child: pill),
    );
  }

  /// 往上展開的清單（`.chat-background-list`）：在膠囊上方 8、對著膠囊置中並夾限於螢幕左右邊界內，
  /// 高度上限為視口高度的 50%，超出時於內部捲動。
  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    if (!_shown) return const SizedBox.shrink();
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final pane = widget.paneWidth ?? info.overlaySize.width;
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final edge = 8 * k;
    final overlayW = info.overlaySize.width;
    final overlayH = info.overlaySize.height;
    final width = math.max(160 * k, math.min(420 * k, math.min(pane - 32 * k, overlayW - edge * 2)));
    final maxLeft = math.max(edge, overlayW - width - edge);
    final left = (anchor.center.dx - width / 2).clamp(edge, maxLeft).toDouble();
    final safeTop = MediaQuery.paddingOf(context).top + edge;
    final spaceAbove = math.max(120 * k, anchor.top - 8 * k - safeTop);
    final maxHeight = math.min(overlayH * 0.5, spaceAbove);
    return Positioned(
      left: left,
      bottom: overlayH - anchor.top + 8 * k,
      width: width,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: TapRegion(
          groupId: _group,
          onTapOutside: (_) => _close(),
          child: _List(
            tasks: widget.tasks,
            onInspectShell: widget.onInspectShell,
            onStopShell: widget.onStopShell,
            onStopAll: widget.onStopAll,
            onClose: _close,
          ),
        ),
      ),
    );
  }
}

/// 後台在跑的命令（`.chat-background-list`）：上面「后台在跑的命令」與一句說明，一個命令一列，
/// 點擊可展開完整命令，並可選顯示查看／停止按鈕。
class _List extends StatefulWidget {
  const _List({required this.tasks, this.onInspectShell, this.onStopShell, this.onStopAll, required this.onClose});

  final List<BackgroundTask> tasks;
  final void Function(String id)? onInspectShell;
  final void Function(String id)? onStopShell;
  final VoidCallback? onStopAll;
  final VoidCallback onClose;

  @override
  State<_List> createState() => _ListState();
}

class _ListState extends State<_List> {
  final _expanded = <int>{};

  void _toggle(int index) {
    setState(() {
      if (!_expanded.remove(index)) _expanded.add(index);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final now = clock.now().millisecondsSinceEpoch;
    final base = TapText.sans(12.5 * _u, height: 12.5 * _u * 1.5, color: c.fg);
    final muted = TapText.sans(11.5 * _u, height: 11.5 * _u * 1.5, color: c.mutedFg);
    final touch = UiScale.touchOf(context);
    final k = touch ? 1.0 : desktopPx;
    final hasActions = widget.onInspectShell != null || widget.onStopShell != null;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        padding: EdgeInsets.fromLTRB(12 * k, 10 * k, 12 * k, 12 * k),
        decoration: BoxDecoration(
          color: c.panelBg,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
          boxShadow: scaledShadows(theme.shadows.shadowOverlay, k),
        ).withInset(scaledShadows(theme.shadows.overlayInset, k)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: EdgeInsets.only(bottom: 6 * k),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                spacing: 8 * k,
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8 * k,
                      runSpacing: 4 * k,
                      crossAxisAlignment: WrapCrossAlignment.end,
                      children: [
                        Text('后台在跑的命令', style: base.copyWith(fontWeight: tapWeight(FontWeight.w600))),
                        Text('跑完会通知 CLI，它接着处理', style: muted),
                      ],
                    ),
                  ),
                  if (widget.onStopAll != null)
                    _ShellActionButton(
                      icon: TapIcon.circleStop,
                      label: '全部停止',
                      danger: true,
                      touch: touch,
                      k: k,
                      onTap: () {
                        widget.onStopAll!();
                        widget.onClose();
                      },
                    ),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (index, task) in widget.tasks.indexed) ...[
                      if (index > 0) SizedBox(height: 8 * k),
                      _TaskItem(
                        task: task,
                        now: now,
                        expanded: _expanded.contains(index),
                        hasActions: hasActions,
                        touch: touch,
                        k: k,
                        base: base,
                        onToggle: () => _toggle(index),
                        onInspect: widget.onInspectShell == null
                            ? null
                            : () {
                                widget.onInspectShell!(task.command);
                                widget.onClose();
                              },
                        onStop: widget.onStopShell == null ? null : () => widget.onStopShell!(task.command),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TaskItem extends StatelessWidget {
  const _TaskItem({
    required this.task,
    required this.now,
    required this.expanded,
    required this.hasActions,
    required this.touch,
    required this.k,
    required this.base,
    required this.onToggle,
    this.onInspect,
    this.onStop,
  });

  final BackgroundTask task;
  final int now;
  final bool expanded;
  final bool hasActions;
  final bool touch;
  final double k;
  final TextStyle base;
  final VoidCallback onToggle;
  final VoidCallback? onInspect;
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final code = codeTones(c, dark: TapTheme.of(context).dark);
    final hasDesc = task.description != null && task.description!.isNotEmpty;
    final label = taskLabel(task);
    final elapsed = duration(math.max(0, now - task.startedAt));
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 2 * k,
        children: [
          FocusTap(
            onTap: onToggle,
            radius: TapSizes.radiusSm * k,
            unit: k,
            child: Semantics(
              container: true,
              button: true,
              expanded: expanded,
              label: '$label，$elapsed，点击${expanded ? '收起' : '展开'}完整命令',
              onTap: onToggle,
              excludeSemantics: true,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onToggle,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 2 * k,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      spacing: 8 * k,
                      children: [
                        Expanded(
                          child: Text(
                            label,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: base,
                          ),
                        ),
                        Text(
                          elapsed,
                          style: base.copyWith(color: c.mutedFg, fontFeatures: const [FontFeature.tabularFigures()]),
                        ),
                      ],
                    ),
                    if (!expanded && hasDesc)
                      Text(
                        task.command,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(11.5 * _u, height: 11.5 * _u * 1.5, color: c.mutedFg),
                      ),
                    if (expanded && task.command.isNotEmpty)
                      Container(
                        margin: EdgeInsets.only(top: 4 * k),
                        padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
                        decoration: BoxDecoration(
                          color: code.codeBg,
                          border: Border.all(color: code.codeBorder, width: k),
                          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                        ),
                        child: Text(
                          task.command,
                          style: TapText.mono(11.2 * _u, height: 11.2 * _u * 1.5, color: code.codeFg),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (hasActions)
            Padding(
              padding: EdgeInsets.only(top: 4 * k),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: 6 * k,
                children: [
                  if (onInspect != null)
                    _ShellActionButton(
                      icon: TapIcon.squareTerminal,
                      label: '查看',
                      danger: false,
                      touch: touch,
                      k: k,
                      onTap: onInspect!,
                    ),
                  if (onStop != null)
                    _ShellActionButton(
                      icon: TapIcon.circleStop,
                      label: '停止',
                      danger: true,
                      touch: touch,
                      k: k,
                      onTap: onStop!,
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _ShellActionButton extends StatelessWidget {
  const _ShellActionButton({
    required this.icon,
    required this.label,
    required this.danger,
    required this.touch,
    required this.k,
    required this.onTap,
  });

  final TapIcon icon;
  final String label;
  final bool danger;
  final bool touch;
  final double k;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final fg = danger ? c.destructive : c.fg2;
    final bg = danger ? mix(c.destructive, 0.1, c.surface) : c.muted;
    return TouchHitPad(
      minHeight: touch ? 36 : 0,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: label,
          onTap: onTap,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Container(
              height: touch ? 30 : 24 * k,
              padding: EdgeInsets.symmetric(horizontal: 8 * k),
              decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4 * k,
                children: [
                  TapIconView(icon, size: 13 * k, color: fg),
                  Text(
                    label,
                    style: TapText.sans(11.2 * _u, height: 11.2 * _u * 1.4, weight: FontWeight.w500, color: fg),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
