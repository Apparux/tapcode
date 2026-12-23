// 團隊成員名稱旁的上下文與額度小圖示，以及點擊浮出的詳情卡片。
// 上下文實心圓（ContextPie）與額度圈（QuotaRing）直接共用 ui/status_gauges.dart，不複製繪製程式碼。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../cli/agy_auto_mode.dart' show cachedAgyMemberAutoStatus, ensureAgyMemberAutoStatus, invalidateAgyAutoCache;
import '../../logic/cpa_quota.dart';
import '../../plugins/host.dart' show cpaQuotaPlugin;
import '../../state/cpa_quota.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../session/cpa_pool_card.dart';

import '../../logic/anchor_place.dart';
import '../../logic/limits.dart' show Limit, Pace, limitLabel, resetText;
import '../../logic/settings_nav.dart' show agentLabel;
import '../../logic/team.dart';
import '../../logic/usage.dart' show formatTokens;
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/agent_icon.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/float_portal.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/metric_cards.dart' show metricTabular;
import '../../ui/no_select_tap.dart';
import '../../ui/option_menu.dart' show FastModeIndicator;
import '../../ui/status_gauges.dart';
import '../../ui/theme_part.dart';
import '../../ui/theme_surface.dart';
import 'member_cli_scope.dart' show memberStateText;

/// JS 的 Math.round：剛好一半時往正無限大進位。
int _round(num value) {
  final down = value.floor();
  return value - down >= 0.5 ? down + 1 : down;
}

/// 團隊頁與獨立路由的手機檢查器使用同一台伺服器的額度快取與 Antigravity Auto 可用性快取。
class TeamMemberQuotaScope extends InheritedWidget {
  const TeamMemberQuotaScope({super.key, required this.api, this.space, required super.child});
  final Api api;
  final ServerSpace? space;
  @override
  bool updateShouldNotify(TeamMemberQuotaScope oldWidget) =>
      !identical(api, oldWidget.api) || !identical(space, oldWidget.space);
}

/// 成員名稱旁的上下文與額度小圖示；@ 成員清單只顯示圖示，不攔截點擊。
class TeamMemberStatusInline extends StatefulWidget {
  const TeamMemberStatusInline({
    super.key,
    required this.member,
    this.quota = const [],
    this.interactive = true,
    this.now,
  });

  final TeamMember member;
  final List<Pace> quota;
  final bool interactive;

  /// 目前時刻（毫秒；測試時可固定，平常照系統時鐘）。
  final int Function()? now;

  @override
  State<TeamMemberStatusInline> createState() => _TeamMemberStatusInlineState();
}

class _TeamMemberStatusInlineState extends State<TeamMemberStatusInline> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();
  late final _enter = AnimationController(vsync: this, duration: TapMotion.fast);
  final _group = Object();

  /// 詳情開著（只有點擊才打開，見 [_toggle]）。
  var _pinned = false;
  var _listening = false;
  Size? _screen;
  Api? _api;
  ServerSpace? _space;
  CpaQuotaStore? _pool;

  @override
  void initState() {
    super.initState();
    cpaQuotaPlugin.addListener(_pluginChanged);
  }

  void _pluginChanged() {
    _bindPool();
    _poolChanged();
  }

  void _poolChanged() {
    if (mounted) setState(() {});
  }

  void _bindPool() {
    final api = _api;
    final next = cpaQuotaPlugin.value && api != null ? cpaQuotaStoreOf(api, widget.member.agent) : null;
    if (identical(next, _pool)) return;
    _pool?.removeListener(_poolChanged);
    _pool = next;
    next?.addListener(_poolChanged);
    if (next != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(next, _pool) && cpaQuotaPlugin.value) unawaited(next.load());
      });
    }
  }

  @override
  void didUpdateWidget(TeamMemberStatusInline oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.member.agent != oldWidget.member.agent) _bindPool();
    if (widget.member.agent == 'agy' &&
        oldWidget.member.sessionId == widget.member.sessionId &&
        oldWidget.member.cliStatus?.permissionMode != widget.member.cliStatus?.permissionMode &&
        _space != null) {
      invalidateAgyAutoCache(_space!, widget.member.sessionId);
    }
  }

  bool get _open => _pinned;

  void _sync() {
    if (!mounted) return;
    if (_open && !_portal.isShowing) {
      _portal.show();
      _enter.forward(from: 0);
      _listen(true);
    } else if (!_open && _portal.isShowing) {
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

  /// 點圖示打開詳情，再點一次關閉；點外面、按 Esc 也關閉，避免滑鼠移出圖示後浮層殘留。原本懸停打開之後
  /// 使用者自然會點一下圖示，這一下把它固定住了，滑鼠移開只清掉懸停的狀態，詳情就一直開著。現在不再照懸停打開。
  void _toggle() {
    setState(() => _pinned = !_pinned);
    _sync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = context.dependOnInheritedWidgetOfExactType<TeamMemberQuotaScope>();
    _api = scope?.api;
    _space = scope?.space;
    _bindPool();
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
    cpaQuotaPlugin.removeListener(_pluginChanged);
    _pool?.removeListener(_poolChanged);
    _listen(false);
    _enter.dispose();
    super.dispose();
  }

  String _semanticsLabel(TeamMemberMetrics metrics) {
    final parts = <String>['${widget.member.displayName} 状态'];
    if (metrics.context case final ctx?) parts.add('上下文已用 ${ctx.percent}%');
    if (metrics.model case final model? when model.isNotEmpty) parts.add('模型 $model');
    if (metrics.ring.main case final main?) parts.add('额度 ${_round(main.usedPercent)}%');
    return parts.join('，');
  }

  @override
  Widget build(BuildContext context) {
    final nowMs = widget.now?.call() ?? DateTime.now().millisecondsSinceEpoch;
    final member = widget.member;
    final space = _space;
    final checkAgyAuto =
        member.agent == 'agy' &&
        !member.isStandby &&
        !member.sessionId.startsWith('pending:') &&
        member.cliStatus?.permissionMode == 'auto' &&
        space != null &&
        space.capabilities['agentAutoMode'] == true;
    final agyAuto = checkAgyAuto ? cachedAgyMemberAutoStatus(space, member.sessionId) : null;
    if (checkAgyAuto && agyAuto == null) {
      ensureAgyMemberAutoStatus(space: space, api: space.api, sessionId: member.sessionId, onUpdated: _poolChanged);
    }
    final metrics = resolveMemberMetrics(
      member,
      quota: widget.quota,
      extraLimits: cpaQuotaPlugin.value ? cpaPoolLimits(_pool?.snapshot) : const [],
      now: nowMs,
      agyAutoStatus: agyAuto,
      awaitAgyAutoCheck: checkAgyAuto,
    );
    if (!metrics.hasInlineBadge) return const SizedBox.shrink();

    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final warnText = mix(c.warning, 0.7, c.fg);

    final badgeContent = _InlineVisual(metrics: metrics, warnText: warnText);
    if (!widget.interactive) return badgeContent;

    final pill = Container(
      padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 1.5 * k),
      decoration: BoxDecoration(
        color: _open ? c.muted : null,
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: badgeContent,
    );

    return FloatPortal.layoutBuilder(
      controller: _portal,
      onPop: _closeAll,
      overlayChildBuilder: (context, info) => _detailLayer(context, info, metrics, nowMs),
      child: TapRegion(
        groupId: _group,
        child: Semantics(
          container: true,
          button: true,
          label: _semanticsLabel(metrics),
          excludeSemantics: true,
          onTap: _toggle,
          child: NoSelectTap(behavior: HitTestBehavior.opaque, onTap: _toggle, child: pill),
        ),
      ),
    );
  }

  Widget _detailLayer(BuildContext context, OverlayChildLayoutInfo info, TeamMemberMetrics metrics, int nowMs) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final overlay = info.overlaySize;
    final media = MediaQuery.paddingOf(context);
    final width = math.min((metrics.poolQuota ? 420 : 264) * 13 / 14, overlay.width - 16 * k);
    final place = anchorPlace(
      rect: (top: anchor.top, bottom: anchor.bottom, left: anchor.left),
      natural: metrics.poolQuota ? 400.0 : 280.0,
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
                label: '${widget.member.displayName} 状态详情',
                child: ThemePart(
                  part: 'popover',
                  effects: false,
                  builder: (context, part) => GlassContainer(
                    fade: curve,
                    constraints: BoxConstraints(maxHeight: math.max(120.0, place.height)),
                    padding: EdgeInsets.all(10 * k),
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
                    child: SingleChildScrollView(
                      child: _MemberDetailBody(
                        member: widget.member,
                        metrics: metrics,
                        nowMs: nowMs,
                        pool: metrics.poolQuota ? _pool : null,
                      ),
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

/// 成員名稱旁實際繪製的小圖示列：
/// - 尚未啟動：不畫上下文圈，仍可顯示已知的帳號額度與選用的模型。
/// - 已啟動：上下文實心圓（ContextPie）＋ 額度圈（QuotaRing）；兩者皆無時若已知模型則顯示模型標籤。
class _InlineVisual extends StatelessWidget {
  const _InlineVisual({required this.metrics, required this.warnText});

  final TeamMemberMetrics metrics;
  final Color warnText;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    Widget modelPill(String model) => Container(
      padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 0.5 * k),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(4 * k)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 2 * k,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 112 * k),
            child: Text(
              model,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TapText.mono(10.0, height: 14.5, color: c.fg2),
            ),
          ),
          if (metrics.fast) const FastModeIndicator(),
        ],
      ),
    );

    final ctx = metrics.context;
    final hasQuota = metrics.hasQuotaRing;
    if (ctx == null && !hasQuota) {
      final model = metrics.model;
      return model == null || model.isEmpty ? const SizedBox.shrink() : modelPill(model);
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4 * k,
      children: [
        if (metrics.standby && metrics.model != null) modelPill(metrics.model!),
        if (ctx != null)
          ContextPie(
            percent: ctx.percent,
            color: metrics.contextHigh ? warnText : c.mutedFg,
            size: 13,
            high: metrics.contextHigh,
          ),
        if (hasQuota) QuotaRing(parts: metrics.ring, color: metrics.quotaHigh ? warnText : c.mutedFg, size: 14),
      ],
    );
  }
}

/// 點開或滑過後的成員狀態詳情卡片內容。
class _MemberDetailBody extends StatelessWidget {
  const _MemberDetailBody({required this.member, required this.metrics, required this.nowMs, required this.pool});
  final CpaQuotaStore? pool;

  final TeamMember member;
  final TeamMemberMetrics metrics;
  final int nowMs;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final warnText = mix(c.warning, 0.7, c.fg);
    final ctx = metrics.context;
    final hasMeta =
        (metrics.model != null && metrics.model!.isNotEmpty) ||
        (metrics.effort != null && metrics.effort!.isNotEmpty) ||
        (metrics.mode != null && metrics.mode!.isNotEmpty);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        Row(
          spacing: 6 * k,
          children: [
            AgentIcon(member.agent, size: 14),
            Expanded(
              child: Text(
                member.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12.2, height: 17.0, weight: FontWeight.w600, color: c.fg),
              ),
            ),
            Text(
              '${agentLabel(member.agent)} · ${memberStateText(context, member)}',
              style: TapText.sans(10.5, height: 15.0, color: c.mutedFg),
            ),
          ],
        ),
        if (ctx != null)
          Container(
            padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 7 * k),
            decoration: BoxDecoration(
              color: c.surface,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: Row(
              spacing: 7 * k,
              children: [
                ContextPie(
                  percent: ctx.percent,
                  color: metrics.contextHigh ? warnText : c.mutedFg,
                  size: 14,
                  high: metrics.contextHigh,
                ),
                Expanded(
                  child: Text(
                    '上下文已用 ${ctx.percent}%',
                    style: TapText.sans(
                      11.5,
                      height: 16.0,
                      weight: FontWeight.w600,
                      color: metrics.contextHigh ? warnText : c.fg,
                    ).copyWith(fontFeatures: metricTabular),
                  ),
                ),
                Text(
                  '${formatTokens(ctx.tokens)} / ${formatTokens(ctx.window)}',
                  style: TapText.mono(10.5, height: 15.0, color: c.mutedFg).copyWith(fontFeatures: metricTabular),
                ),
              ],
            ),
          ),
        if (hasMeta)
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 4 * k,
            children: [
              if (metrics.model case final model? when model.isNotEmpty)
                _MetaRow(label: '模型', value: metrics.fast ? '$model · 快速模式' : model),
              if (metrics.effort case final effort? when effort.isNotEmpty) _MetaRow(label: '思考强度', value: effort),
              if (metrics.mode case final mode? when mode.isNotEmpty) _MetaRow(label: '审批模式', value: mode),
            ],
          ),
        if (pool case final store?) ...[
          Container(height: k, color: c.border),
          CpaPoolCard(
            store: store,
            compact: true,
            readOnly: true,
            now: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
          ),
        ] else if (metrics.limits.isNotEmpty) ...[
          Container(height: k, color: c.border),
          Row(
            spacing: 5 * k,
            children: [
              if (metrics.hasQuotaRing)
                QuotaRing(parts: metrics.ring, color: metrics.quotaHigh ? warnText : c.mutedFg, size: 14),
              Text(
                '${agentLabel(member.agent)} 额度',
                style: TapText.sans(11.0, height: 15.5, weight: FontWeight.w600, color: c.mutedFg),
              ),
            ],
          ),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 5 * k,
            children: [for (final limit in metrics.limits) _LimitRow(limit: limit, nowMs: nowMs, warnText: warnText)],
          ),
        ],
      ],
    );
  }
}

class _MetaRow extends StatelessWidget {
  const _MetaRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Row(
      spacing: 8 * k,
      children: [
        Text(label, style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(11.2, height: 16.0, weight: FontWeight.w500, color: c.fg),
          ),
        ),
      ],
    );
  }
}

class _LimitRow extends StatelessWidget {
  const _LimitRow({required this.limit, required this.nowMs, required this.warnText});

  final Limit limit;
  final int nowMs;
  final Color warnText;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final used = _round(limit.usedPercent);
    final high = used >= quotaHigh;
    final reset = resetText(limit.resetsAt, nowMs);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 1.5 * k,
      children: [
        Row(
          spacing: 6 * k,
          children: [
            Expanded(
              child: Text(
                limitLabel(limit),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(11.2, height: 16.0, color: c.fg2),
              ),
            ),
            Text(
              '$used%',
              style: TapText.mono(
                11.2,
                height: 16.0,
                weight: FontWeight.w600,
                color: high ? warnText : c.fg,
              ).copyWith(fontFeatures: metricTabular),
            ),
          ],
        ),
        if (reset.isNotEmpty) Text(reset, style: TapText.sans(10.2, height: 14.5, color: c.mutedFg)),
      ],
    );
  }
}
