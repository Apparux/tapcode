// 成員工作中（running、waiting_approval）這一輪最新助理回覆的一行即時進度列，點擊展開全文（MarkdownView）。
// 進度不寫入時間線，一輪完成後照舊由後端寫入結論卡；空閒、休眠、待啟動等狀態不顯示。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../logic/anchor_place.dart';
import '../../logic/team.dart';
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart' show TouchHitPad, mix;
import '../../ui/float_portal.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/markdown.dart' show MarkdownView;
import '../../ui/metric_cards.dart' show metricTabular;
import '../../ui/no_select_tap.dart';
import '../../ui/theme_part.dart';
import '../../ui/theme_surface.dart';
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart';
import 'team_member_avatar.dart';

/// 成員名稱旁（或手機／檢查器名稱下一行）的一行即時進度，點擊浮出完整 Markdown 內容。
class TeamMemberProgressInline extends StatefulWidget {
  const TeamMemberProgressInline({super.key, required this.member, this.now, this.maxWidth});

  final TeamMember member;

  /// 目前時刻（毫秒；測試時可固定，平常照系統時鐘並每 30 秒自動更新相對時間）。
  final int Function()? now;

  /// 在電腦版卡頭同行排列時可限制最大寬度，避免把同行其餘元素擠走；null 表示照外層約束。
  final double? maxWidth;

  @override
  State<TeamMemberProgressInline> createState() => _TeamMemberProgressInlineState();
}

class _TeamMemberProgressInlineState extends State<TeamMemberProgressInline> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();
  late final _enter = AnimationController(vsync: this, duration: TapMotion.fast);
  final _group = Object();

  /// 進度詳情開著（與上下文／額度圖示一致，只在點擊時打開，見 [_toggle]）。
  var _pinned = false;
  var _listening = false;
  Timer? _clockTimer;
  Size? _screen;

  bool get _open => _pinned;

  int _clockNow() => widget.now?.call() ?? DateTime.now().millisecondsSinceEpoch;

  ({String summary, String fullText, String timeText})? _currentInfo() =>
      visibleMemberProgress(widget.member, now: _clockNow());

  void _syncClockTimer() {
    final active = widget.now == null && _currentInfo() != null;
    if (active && _clockTimer == null) {
      _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (mounted) setState(() {});
      });
    } else if (!active && _clockTimer != null) {
      _clockTimer?.cancel();
      _clockTimer = null;
    }
  }

  void _sync() {
    if (!mounted) return;
    final hasInfo = _currentInfo() != null;
    if (_open && hasInfo && !_portal.isShowing) {
      _portal.show();
      _enter.forward(from: 0);
      _listen(true);
    } else if ((!_open || !hasInfo) && _portal.isShowing) {
      _portal.hide();
      _listen(false);
    }
  }

  void _listen(bool on) {
    if (on == _listening) return;
    _listening = on;
    on
        ? FocusManager.instance.addEarlyKeyEventHandler(_escape)
        : FocusManager.instance.removeEarlyKeyEventHandler(_escape);
  }

  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    _closeAll();
    return KeyEventResult.handled;
  }

  void _closeAll() {
    if (!_pinned) return;
    setState(() => _pinned = false);
    _sync();
  }

  /// 點進度列打開全文，再點一次關閉；點外面、點關閉鍵或按 Esc 也關閉（不再隨滑鼠移入打開）。
  void _toggle() {
    setState(() => _pinned = !_pinned);
    _sync();
  }

  @override
  void initState() {
    super.initState();
    _syncClockTimer();
  }

  @override
  void didUpdateWidget(covariant TeamMemberProgressInline old) {
    super.didUpdateWidget(old);
    _syncClockTimer();
    if (_currentInfo() == null && _open) {
      _pinned = false;
      WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final size = MediaQuery.sizeOf(context);
    final changed = _screen != null && _screen != size;
    _screen = size;
    if ((changed || !TickerMode.valuesOf(context).enabled) && _open) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _closeAll();
      });
    }
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    _listen(false);
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final info = _currentInfo();
    if (info == null) return const SizedBox.shrink();

    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final dotColor = widget.member.isWaitingApproval ? c.warning : c.success;
    final semanticsLabel =
        '${widget.member.displayName} 当前进度：${info.summary}${info.timeText.isEmpty ? '' : '，${info.timeText}'}';

    final pill = Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2.5 * k),
      decoration: BoxDecoration(
        color: _open ? c.muted : mix(c.muted, 0.72, c.bg),
        border: Border.all(color: _open ? mix(c.brand, 0.35, c.border) : c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5 * k,
        children: [
          Container(
            width: 5.5 * k,
            height: 5.5 * k,
            decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
          ),
          Flexible(
            child: Text(
              info.summary,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(11.0, height: 15.5, color: c.fg2),
            ),
          ),
          if (info.timeText.isNotEmpty)
            Text(
              info.timeText,
              maxLines: 1,
              softWrap: false,
              style: TapText.sans(10.2, height: 14.5, color: c.mutedFg).copyWith(fontFeatures: metricTabular),
            ),
        ],
      ),
    );

    final trigger = FloatPortal.layoutBuilder(
      controller: _portal,
      onPop: _closeAll,
      overlayChildBuilder: (context, layout) => _popoverLayer(context, layout, info),
      child: TapRegion(
        groupId: _group,
        child: Semantics(
          container: true,
          button: true,
          label: semanticsLabel,
          excludeSemantics: true,
          onTap: _toggle,
          child: NoSelectTap(behavior: HitTestBehavior.opaque, onTap: _toggle, child: pill),
        ),
      ),
    );

    final limit = widget.maxWidth;
    if (limit == null) return trigger;
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: limit),
      child: trigger,
    );
  }

  Widget _popoverLayer(
    BuildContext context,
    OverlayChildLayoutInfo layout,
    ({String summary, String fullText, String timeText}) info,
  ) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final anchor = MatrixUtils.transformRect(layout.childPaintTransform, Offset.zero & layout.childSize);
    final overlay = layout.overlaySize;
    final media = MediaQuery.paddingOf(context);
    final width = math.min(440 * 13 / 14, overlay.width - 16 * k);
    final place = anchorPlace(
      rect: (top: anchor.top, bottom: anchor.bottom, left: anchor.left),
      natural: 360.0,
      width: width,
      visible: (top: media.top, bottom: overlay.height - media.bottom),
      shift: 0,
      clientWidth: overlay.width,
    );
    final curve = CurvedAnimation(parent: _enter, curve: tapEase);

    return Positioned(
      left: place.left,
      top: place.down ? place.top : null,
      bottom: place.down ? null : overlay.height - (place.top + place.height),
      width: width,
      child: TapRegion(
        groupId: _group,
        onTapOutside: (_) => _closeAll(),
        child: TextFieldTapRegion(
          child: FadeTransition(
            opacity: panelGlass(context) ? kAlwaysCompleteAnimation : curve,
            child: SlideTransition(
              position: Tween(begin: Offset(0, place.down ? -0.03 : 0.03), end: Offset.zero).animate(curve),
              child: Semantics(
                container: true,
                explicitChildNodes: true,
                label: '${widget.member.displayName} 进度详情',
                child: ThemePart(
                  part: 'popover',
                  effects: false,
                  builder: (context, part) => GlassContainer(
                    fade: curve,
                    constraints: BoxConstraints(maxHeight: math.max(140.0, place.height)),
                    padding: EdgeInsets.all(12 * k),
                    decoration: PartSurface(
                      part,
                      paint: ThemePaints.of(context).panel,
                      color: c.panelBg,
                      border: Border.all(color: c.border, width: k),
                      radius: BorderRadius.circular(TapSizes.radiusLg * k),
                      shadows: theme.shadows.shadowFloat,
                      inset: theme.shadows.floatInset,
                      current: c.fg,
                      scale: k,
                    ).decoration(context),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 8 * k,
                      children: [
                        Row(
                          spacing: 6 * k,
                          children: [
                            TeamMemberAvatar(member: widget.member, size: 18 * k, surface: c.panelBg),
                            Expanded(
                              child: Row(
                                spacing: 6 * k,
                                children: [
                                  Flexible(
                                    child: Text(
                                      widget.member.displayName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TapText.sans(12.2, height: 17.0, weight: FontWeight.w600, color: c.fg),
                                    ),
                                  ),
                                  Container(
                                    padding: EdgeInsets.symmetric(horizontal: 5.5 * k, vertical: 1 * k),
                                    decoration: BoxDecoration(
                                      color: c.muted,
                                      borderRadius: BorderRadius.circular(4 * k),
                                    ),
                                    child: Text(
                                      '当前进度',
                                      style: TapText.sans(
                                        10.0,
                                        height: 14.0,
                                        weight: FontWeight.w500,
                                        color: c.mutedFg,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (info.timeText.isNotEmpty)
                              Text(
                                info.timeText,
                                style: TapText.sans(
                                  10.5,
                                  height: 15.0,
                                  color: c.mutedFg,
                                ).copyWith(fontFeatures: metricTabular),
                              ),
                            TouchHitPad(
                              enabled: UiScale.touchOf(context),
                              minWidth: 36,
                              minHeight: 36,
                              child: Semantics(
                                container: true,
                                button: true,
                                label: '关闭进度详情',
                                excludeSemantics: true,
                                onTap: _closeAll,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: _closeAll,
                                  child: Padding(
                                    padding: EdgeInsets.all(UiScale.touchOf(context) ? 6 : 2 * k),
                                    child: TapIconView(TapIcon.x, size: 13, color: c.mutedFg),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        Container(height: k, color: c.border),
                        Flexible(
                          child: SingleChildScrollView(
                            child: ChatText.fromPrefs(
                              context,
                              child: SelectionArea(child: MarkdownView(info.fullText, codeBlockTools: true)),
                            ),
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
    );
  }
}
