// CPA (CLIProxyAPI) 帳號池額度卡片（Bento 風格）：共用於狀態列「整体状况」小框、右側「详情 → 用量与上下文」與 Agent 設定頁預覽。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/cpa_quota.dart';
import '../../logic/limit_resets.dart';
import '../../state/cpa_quota.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, TapButton, TouchHitPad, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart';
import '../../ui/ui_scale.dart';

/// 帳號名稱隱私遮罩（馬賽克）開關，跨狀態列、右側詳情與 Agent 設定頁即時同步。
final cpaPrivacyMasked = ValueNotifier<bool>(false);

const _transparent = Color(0x00000000);
const _quotaHigh = 80;

class CpaPoolCard extends StatefulWidget {
  const CpaPoolCard({
    super.key,
    required this.store,
    this.compact = false,
    this.readOnly = false,
    this.title = '账号池额度',
    this.now,
  });

  final CpaQuotaStore store;

  /// 緊湊模式（用於狀態列小框）：預設收斂顯示最多 3 個帳號，其餘可一鍵展開。
  final bool compact;
  final bool readOnly;
  final String title;
  final DateTime Function()? now;

  @override
  State<CpaPoolCard> createState() => _CpaPoolCardState();
}

class _CpaPoolCardState extends State<CpaPoolCard> {
  var _expanded = false;

  /// 目前展開重置卡抽屜的帳號 `authIndex`（預設全部收合，點擊後展開；同時最多展開一個避免撐開小框）。
  String? _openResetAccount;

  DateTime get _now => widget.now?.call() ?? clock.now();

  void _toggleResets(CpaAccountQuota account) {
    final id = account.id;
    if (id.isEmpty) return;
    setState(() {
      _openResetAccount = _openResetAccount == id ? null : id;
    });
  }

  MetricTone _summaryTone(CpaPoolSummary s) {
    if (s.total == 0) return MetricTone.neutral;
    if (s.available == 0) return MetricTone.destructive;
    if (s.warning > 0 || s.exhausted > 0) return MetricTone.warning;
    return MetricTone.success;
  }

  MetricTone _accountTone(CpaAccountQuota acc) {
    if (acc.disabled || acc.unavailable) return MetricTone.neutral;
    final st = acc.status.trim().toLowerCase();
    if (st == 'exhausted' || st == 'error' || acc.risk == 'critical') return MetricTone.destructive;
    if (st == 'cooldown' || st == 'warning' || acc.risk == 'warning') return MetricTone.warning;
    if (st == 'ok' || st == 'available' || st == 'active' || st == 'ready') return MetricTone.success;
    return MetricTone.neutral;
  }

  Color _accountDotColor(TapColors c, CpaAccountQuota acc) => switch (_accountTone(acc)) {
    MetricTone.success => c.success,
    MetricTone.warning => c.warning,
    MetricTone.destructive => c.destructive,
    _ => c.mutedFg,
  };

  MetricTone _usedTone(double? used) {
    if (used == null) return MetricTone.neutral;
    if (used >= 100) return MetricTone.destructive;
    if (used >= _quotaHigh) return MetricTone.warning;
    return MetricTone.neutral;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.store, cpaPrivacyMasked]),
    builder: (context, _) {
      final c = TapTheme.colorsOf(context);
      final k = cssPx(context);
      final snap = widget.store.snapshot;
      final loading = widget.store.loading && (snap == null || !snap.hasFetched);
      final refreshing = widget.store.refreshing;
      final error = widget.store.error ?? snap?.error;
      final summary = snap?.summary ?? CpaPoolSummary.empty;
      final usage = cpaPoolUsage(snap);
      final accounts = snap?.accounts ?? const <CpaAccountQuota>[];
      final now = _now;
      final nowMs = now.millisecondsSinceEpoch;
      final nextReset = cpaResetShort(summary.nextResetAtMs, null, nowMs);
      final fetchedText = snap != null ? cpaFetchedLabel(snap.fetchedAt, now) : null;
      final masked = cpaPrivacyMasked.value;
      final limit = widget.compact && !_expanded ? 3 : accounts.length;
      final shown = accounts.take(limit).toList(growable: false);
      final hiddenCount = accounts.length - shown.length;

      return BentoCard(
        padding: EdgeInsets.fromLTRB(
          (widget.compact ? 10 : 11) * k,
          (widget.compact ? 9 : 10) * k,
          (widget.compact ? 10 : 11) * k,
          (widget.compact ? 9 : 10) * k,
        ),
        radius: (widget.compact ? TapSizes.radiusMd : TapSizes.radiusLg) * k,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            // 標題列：圖示 + 名稱 + 可用數膠囊 + 隱私馬賽克鈕 + 手動刷新鈕。
            Row(
              spacing: 5 * k,
              children: [
                TapIconView(TapIcon.gauge, size: 12.5 * k, color: c.mutedFg),
                Expanded(
                  child: Text(
                    widget.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.6071, height: 16.5, weight: FontWeight.w600, color: c.fg),
                  ),
                ),
                if (snap != null && summary.total > 0)
                  MetricPill(
                    text: '可用 ${summary.available}/${summary.total}',
                    tone: _summaryTone(summary),
                    dot: true,
                    compact: true,
                  ),
                _PrivacyIconButton(masked: masked, onTap: () => cpaPrivacyMasked.value = !cpaPrivacyMasked.value),
                if (!widget.readOnly)
                  _RefreshIconButton(
                    busy: loading || refreshing,
                    onTap: () => unawaited(widget.store.load(refresh: true, force: true)),
                  ),
              ],
            ),

            if (loading)
              Row(
                spacing: 6 * k,
                children: [
                  Spinner(size: 12 * k, color: c.mutedFg),
                  Text('正在查询账号池额度…', style: TapText.sans(11.1429, height: 16, color: c.mutedFg)),
                ],
              )
            else ...[
              // 摘要膠囊列：與狀態列雙環完全同一口徑（統一顯示「已用 %」），不預設突出重置卡。
              if (snap != null &&
                  (usage.hasSplit ||
                      usage.overallUsedPercent != null ||
                      nextReset != null ||
                      (snap.provider ?? '').isNotEmpty ||
                      fetchedText != null))
                Wrap(
                  spacing: 5 * k,
                  runSpacing: 4 * k,
                  children: [
                    if (usage.shortUsedPercent != null)
                      MetricPill(
                        text: '5h 已用 ${usage.shortUsedPercent!.round()}%',
                        tone: _usedTone(usage.shortUsedPercent),
                        compact: true,
                      ),
                    if (usage.weekUsedPercent != null)
                      MetricPill(
                        text: '本周已用 ${usage.weekUsedPercent!.round()}%',
                        tone: _usedTone(usage.weekUsedPercent),
                        compact: true,
                      ),
                    if (!usage.hasSplit && usage.overallUsedPercent != null)
                      MetricPill(
                        text: '平均已用 ${usage.overallUsedPercent!.round()}%',
                        tone: _usedTone(usage.overallUsedPercent),
                        compact: true,
                      ),
                    if (nextReset != null)
                      MetricPill(
                        text: nextReset == '已重置' ? '即将重置' : '最快 $nextReset 后重置',
                        tone: MetricTone.neutral,
                        compact: true,
                      ),
                    if ((snap.provider ?? '').isNotEmpty)
                      MetricPill(text: cpaProviderLabel(snap.provider!), tone: MetricTone.neutral, compact: true),
                    if (fetchedText != null) MetricPill(text: fetchedText, tone: MetricTone.neutral, compact: true),
                  ],
                ),

              if (error != null && error.isNotEmpty)
                Container(
                  padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
                  decoration: BoxDecoration(
                    color: mix(c.destructive, 0.1, c.surface, space: MixSpace.oklab),
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 6 * k,
                    children: [
                      Padding(
                        padding: EdgeInsets.only(top: 1.5 * k),
                        child: TapIconView(TapIcon.circleAlert, size: 12 * k, color: c.destructive),
                      ),
                      Expanded(
                        child: Text(error, style: TapText.sans(10.6786, height: 15.5, color: c.destructive)),
                      ),
                    ],
                  ),
                ),

              if (accounts.isEmpty && error == null)
                if (snap == null || !snap.configured)
                  Text('尚未配置账号池', style: TapText.sans(11.1429, height: 16, color: c.mutedFg))
                else if (!snap.hasFetched)
                  Row(
                    spacing: 8 * k,
                    children: [
                      Expanded(
                        child: Text(
                          '尚未查询账号池额度，仅在手动点击时从 CPA 获取',
                          style: TapText.sans(11.1429, height: 16, color: c.mutedFg),
                        ),
                      ),
                      if (!widget.readOnly)
                        TapButton(
                          label: '查询额度',
                          small: true,
                          busy: loading || refreshing,
                          onPressed: loading || refreshing
                              ? null
                              : () => unawaited(widget.store.load(refresh: true, force: true)),
                        ),
                    ],
                  )
                else
                  Text('当前筛选下没有账号记录', style: TapText.sans(11.1429, height: 16, color: c.mutedFg))
              else if (shown.isNotEmpty)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6 * k,
                  children: [
                    for (final (index, account) in shown.indexed) ...[
                      if (index > 0) Container(height: k, color: c.border.withValues(alpha: 0.7)),
                      _AccountRow(
                        account: account,
                        store: widget.store,
                        now: now,
                        nowMs: nowMs,
                        masked: masked,
                        dotColor: _accountDotColor(c, account),
                        tone: _accountTone(account),
                        resetsOpen: _openResetAccount == account.id && account.id.isNotEmpty,
                        onToggleResets: widget.readOnly ? null : () => _toggleResets(account),
                      ),
                    ],
                  ],
                ),

              if (widget.compact && accounts.length > 3)
                _ExpandToggle(
                  expanded: _expanded,
                  hiddenCount: hiddenCount,
                  total: accounts.length,
                  onTap: () => setState(() => _expanded = !_expanded),
                ),
            ],
          ],
        ),
      );
    },
  );
}

/// 格式化重置卡到期日期：同年顯示 `M/d HH:mm 到期`，跨年顯示 `yyyy/M/d HH:mm 到期`；3 天內標記為即將到期。
({String text, bool soon}) _creditExpiryInfo(int? expiresAt, DateTime now) {
  if (expiresAt == null || expiresAt <= 0) return (text: '不会过期', soon: false);
  final at = DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000);
  String two(int n) => n.toString().padLeft(2, '0');
  final time = '${two(at.hour)}:${two(at.minute)}';
  final sameDay = at.year == now.year && at.month == now.month && at.day == now.day;
  final dateText = sameDay
      ? '今天 $time'
      : (at.year == now.year ? '${at.month}/${at.day} $time' : '${at.year}/${at.month}/${at.day} $time');
  final diffSecs = expiresAt - (now.millisecondsSinceEpoch ~/ 1000);
  final soon = diffSecs <= 3 * 86400;
  return (text: '$dateText 到期', soon: soon);
}

/// 將帳號視窗拆為與狀態列一致的雙環結構：外圈本周（長窗）、內圈 5 小時（短窗）；
/// 若屬多模型視窗（如 3 個以上非 5h/本周項目），保留為獨立模型清單改以迷你單環顯示。
({CpaQuotaWindow? outer, CpaQuotaWindow? inner, List<CpaQuotaWindow> extras, bool useDualRing}) _splitAccountRings(
  List<CpaQuotaWindow> windows,
) {
  if (windows.isEmpty) return (outer: null, inner: null, extras: const [], useDualRing: false);
  CpaQuotaWindow? shortWin;
  CpaQuotaWindow? weekWin;
  final others = <CpaQuotaWindow>[];
  for (final w in windows) {
    final role = cpaWindowRole(w);
    if (role == 'short' && shortWin == null) {
      shortWin = w;
    } else if (role == 'week' && weekWin == null) {
      weekWin = w;
    } else {
      others.add(w);
    }
  }
  if (shortWin != null || weekWin != null) {
    return (outer: weekWin, inner: shortWin, extras: others, useDualRing: true);
  }
  if (windows.length <= 2) {
    return (
      outer: windows.length == 2 ? windows[1] : windows[0],
      inner: windows.length == 2 ? windows[0] : null,
      extras: const [],
      useDualRing: true,
    );
  }
  return (outer: null, inner: null, extras: windows, useDualRing: false);
}

String _shortWindowLabel(CpaQuotaWindow w) {
  final role = cpaWindowRole(w);
  if (role == 'short') return '5h';
  if (role == 'week') return '本周';
  return w.label.isNotEmpty ? w.label : w.id;
}

class _AccountRow extends StatelessWidget {
  const _AccountRow({
    required this.account,
    required this.store,
    required this.now,
    required this.nowMs,
    required this.masked,
    required this.dotColor,
    required this.tone,
    required this.resetsOpen,
    required this.onToggleResets,
  });

  final CpaAccountQuota account;
  final CpaQuotaStore store;
  final DateTime now;
  final int nowMs;
  final bool masked;
  final Color dotColor;
  final MetricTone tone;
  final bool resetsOpen;
  final VoidCallback? onToggleResets;

  bool get _supportsResets => account.id.isNotEmpty && account.resetCredits != null;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final tag = (account.planType ?? '').isNotEmpty ? account.planType! : cpaProviderLabel(account.provider);
    final note = account.error ?? account.statusMessage;
    final rawName = account.label.isNotEmpty ? account.label : (account.email ?? account.id);
    final displayName = masked ? cpaMaskLabel(rawName) : rawName;
    final availableResets = account.resetCredits?.available ?? 0;
    final rings = _splitAccountRings(account.windows);
    final dimmed = account.disabled || account.unavailable;

    // 文字指標依「內圈（5h）→ 外圈（本周）→ 其餘」順序排開，與狀態列上下兩行口徑一致。
    final orderedMetrics = <CpaQuotaWindow>[
      if (rings.inner != null) rings.inner!,
      if (rings.outer != null) rings.outer!,
      ...rings.extras,
    ];

    return Padding(
      padding: EdgeInsets.only(top: 2 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: 9 * k,
            children: [
              if (rings.useDualRing)
                _QuotaDualRing(outer: rings.outer, inner: rings.inner, size: 26 * k, dimmed: dimmed),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 3 * k,
                  children: [
                    Row(
                      spacing: 5 * k,
                      children: [
                        Container(
                          width: 5.5 * k,
                          height: 5.5 * k,
                          decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                        ),
                        Expanded(
                          child: Text(
                            displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: masked
                                ? TapText.mono(11.1429, height: 16, weight: FontWeight.w500, color: c.fg2)
                                : TapText.sans(
                                    11.1429,
                                    height: 16,
                                    weight: FontWeight.w500,
                                    color: dimmed ? c.fg2 : c.fg,
                                  ),
                          ),
                        ),
                        if (tag.isNotEmpty) MetricPill(text: tag, tone: MetricTone.neutral, compact: true),
                        MetricPill(
                          text: cpaStatusLabel(account.status, risk: account.risk),
                          tone: tone,
                          compact: true,
                        ),
                        if (_supportsResets && onToggleResets != null)
                          _ResetTriggerButton(
                            available: availableResets,
                            known: account.resetCredits != null,
                            open: resetsOpen,
                            onTap: onToggleResets!,
                          ),
                      ],
                    ),
                    if (rings.useDualRing && orderedMetrics.isNotEmpty)
                      Wrap(
                        spacing: 10 * k,
                        runSpacing: 2.5 * k,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [for (final w in orderedMetrics) _WindowMetricInline(window: w, nowMs: nowMs)],
                      )
                    else if (!rings.useDualRing && rings.extras.isNotEmpty)
                      Wrap(
                        spacing: 6 * k,
                        runSpacing: 4 * k,
                        children: [
                          for (final w in rings.extras) _WindowMiniRingChip(window: w, nowMs: nowMs, dimmed: dimmed),
                        ],
                      )
                    else if (note != null && note.isNotEmpty)
                      Text(
                        note,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(
                          10.2143,
                          height: 14.8,
                          color: account.error != null ? c.destructive : c.mutedFg,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (_supportsResets && resetsOpen)
            _AccountResetsDrawer(key: ValueKey('resets-${account.id}'), account: account, store: store, now: now),
        ],
      ),
    );
  }
}

/// 單帳號同心雙環額度圈（與狀態列 `_QuotaRing` 一致：外圈本周、內圈 5 小時，從 12 點鐘方向順時針畫已用比例）。
class _QuotaDualRing extends StatelessWidget {
  const _QuotaDualRing({required this.outer, required this.inner, required this.size, this.dimmed = false});

  final CpaQuotaWindow? outer;
  final CpaQuotaWindow? inner;
  final double size;
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final p = metricPalette(context);
    final baseColor = dimmed ? c.mutedFg : c.fg2;
    final trackColor = mix(c.fg, theme.dark ? 0.18 : 0.12, _transparent);
    final parts = [
      if (outer != null) '${_shortWindowLabel(outer!)}已用${outer!.usedPercent.round()}%',
      if (inner != null) '${_shortWindowLabel(inner!)}已用${inner!.usedPercent.round()}%',
    ].join('，');
    return Semantics(
      label: parts,
      excludeSemantics: true,
      child: CustomPaint(
        size: Size.square(size),
        painter: _QuotaDualRingPainter(
          outer: outer,
          inner: inner,
          base: baseColor,
          track: trackColor,
          warn: p.warnText,
          danger: c.destructive,
        ),
      ),
    );
  }
}

class _QuotaDualRingPainter extends CustomPainter {
  _QuotaDualRingPainter({
    required this.outer,
    required this.inner,
    required this.base,
    required this.track,
    required this.warn,
    required this.danger,
  });

  final CpaQuotaWindow? outer;
  final CpaQuotaWindow? inner;
  final Color base;
  final Color track;
  final Color warn;
  final Color danger;

  @override
  void paint(Canvas canvas, Size size) {
    final rings = <CpaQuotaWindow>[?outer, ?inner];
    if (rings.isEmpty) return;
    // 與狀態列 QuotaRing 相同的 18 格幾何比例：單圈半徑 6.75 線寬 2.5，雙圈半徑 [7.5, 3.75] 線寬 2.25。
    final radii = rings.length == 1 ? const [6.75] : const [7.5, 3.75];
    final stroke = rings.length == 1 ? 2.5 : 2.25;
    canvas.save();
    canvas.scale(size.width / 18);
    const center = Offset(9, 9);
    for (final (index, win) in rings.indexed) {
      final radius = radii[index];
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..color = track,
      );
      final used = win.usedPercent.clamp(0.0, 100.0);
      final usedRounded = used.round();
      final empty = win.exhausted || usedRounded >= 100;
      final high = usedRounded >= _quotaHigh;
      final arcColor = empty ? danger : (high ? warn : base);
      final sweep = math.max(1.0, used) / 100 * 2 * math.pi;
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: radius),
        -math.pi / 2,
        sweep,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.round
          ..color = arcColor,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_QuotaDualRingPainter old) =>
      old.outer?.usedPercent != outer?.usedPercent ||
      old.outer?.exhausted != outer?.exhausted ||
      old.inner?.usedPercent != inner?.usedPercent ||
      old.inner?.exhausted != inner?.exhausted ||
      old.base != base ||
      old.track != track ||
      old.warn != warn ||
      old.danger != danger;
}

/// 雙環右側對應的精煉已用百分比與重置時間文字。
class _WindowMetricInline extends StatelessWidget {
  const _WindowMetricInline({required this.window, required this.nowMs});

  final CpaQuotaWindow window;
  final int nowMs;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final p = metricPalette(context);
    final k = cssPx(context);
    final used = window.usedPercent.round().clamp(0, 100);
    final empty = window.exhausted || used >= 100;
    final high = used >= _quotaHigh;
    final valueColor = empty ? c.destructive : (high ? p.warnText : c.fg);
    final reset = cpaResetShort(window.resetsAtMs, window.resetText, nowMs);
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 3.5 * k,
      children: [
        Text(_shortWindowLabel(window), style: TapText.sans(10.0, height: 14, color: c.mutedFg)),
        Text(
          '$used%',
          style: TapText.sans(
            10.2143,
            height: 14,
            weight: FontWeight.w600,
            color: valueColor,
          ).copyWith(fontFeatures: metricTabular),
        ),
        if (reset != null)
          Text(
            reset == '已重置' ? '· $reset' : '· $reset',
            style: TapText.sans(9.6, height: 14, color: c.mutedFg).copyWith(fontFeatures: metricTabular),
          ),
      ],
    );
  }
}

/// 多模型帳號（3 個以上非 5h/本周視窗）改用迷你單圓環膠囊排列。
class _WindowMiniRingChip extends StatelessWidget {
  const _WindowMiniRingChip({required this.window, required this.nowMs, this.dimmed = false});

  final CpaQuotaWindow window;
  final int nowMs;
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final p = metricPalette(context);
    final k = cssPx(context);
    final used = window.usedPercent.round().clamp(0, 100);
    final empty = window.exhausted || used >= 100;
    final high = used >= _quotaHigh;
    final valueColor = empty ? c.destructive : (high ? p.warnText : c.fg);
    final reset = cpaResetShort(window.resetsAtMs, window.resetText, nowMs);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2.5 * k),
      decoration: BoxDecoration(
        color: c.muted.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * k,
        children: [
          _QuotaDualRing(outer: window, inner: null, size: 13 * k, dimmed: dimmed),
          Text(_shortWindowLabel(window), style: TapText.sans(9.8, height: 13.5, color: c.fg2)),
          Text(
            '$used%',
            style: TapText.sans(
              9.8,
              height: 13.5,
              weight: FontWeight.w600,
              color: valueColor,
            ).copyWith(fontFeatures: metricTabular),
          ),
          if (reset != null)
            Text(
              reset,
              style: TapText.sans(9.4, height: 13.5, color: c.mutedFg).copyWith(fontFeatures: metricTabular),
            ),
        ],
      ),
    );
  }
}

/// 帳號列右側低調中性的重置卡入口鈕：預設收合不佔位、不使用刺眼彩色底，點擊才展開查看到期日與核銷。
class _ResetTriggerButton extends StatelessWidget {
  const _ResetTriggerButton({required this.available, required this.known, required this.open, required this.onTap});

  final int available;
  final bool known;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final hasCards = available > 0;
    final label = hasCards ? '重置卡 $available 张' : (known ? '查看重置卡' : '查询重置卡');
    final fg = open ? c.fg : (hasCards ? c.fg2 : c.mutedFg);
    final touch = UiScale.touchOf(context);
    return TouchHitPad(
      minWidth: 36,
      minHeight: 36,
      enabled: touch,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusPill,
        unit: k,
        child: Semantics(
          button: true,
          toggled: open,
          label: label,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Container(
              height: (touch ? 26 : 20) * k,
              padding: EdgeInsets.symmetric(horizontal: hasCards ? 7 * k : 6 * k),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: open ? c.surface : c.muted.withValues(alpha: 0.78),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                border: Border.all(color: open ? c.borderStrong : _transparent),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 3 * k,
                children: [
                  TapIconView(TapIcon.rotateCcw, size: 10.5 * k, color: fg),
                  if (hasCards)
                    Text(
                      '$available',
                      style: TapText.sans(
                        10.0,
                        height: 13.5,
                        weight: FontWeight.w600,
                        color: open ? c.fg : c.fg2,
                      ).copyWith(fontFeatures: metricTabular),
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

/// 單帳號重置卡就地展開抽屜：支援按需重查、查看逐張到期時間，並透過二段式確認防誤觸核銷。
class _AccountResetsDrawer extends StatefulWidget {
  const _AccountResetsDrawer({super.key, required this.account, required this.store, required this.now});

  final CpaAccountQuota account;
  final CpaQuotaStore store;
  final DateTime now;

  @override
  State<_AccountResetsDrawer> createState() => _AccountResetsDrawerState();
}

class _AccountResetsDrawerState extends State<_AccountResetsDrawer> {
  static const _autoCreditKey = '__auto__';

  var _loading = false;
  var _redeeming = false;

  /// 待二次確認的目標重置卡；`__auto__` 表示自動選擇下一張可用卡片，`null` 表示尚未選擇。
  String? _confirmCreditId;
  String? _confirmTitle;

  /// 核銷二段式確認防誤觸延遲（600ms 後方允許點擊「确认使用」）。
  var _confirmArmed = false;
  Timer? _armTimer;

  String? _feedback;
  MetricTone _feedbackTone = MetricTone.neutral;

  @override
  void initState() {
    super.initState();
    // 尚未帶有重置卡資訊時，打開抽屜即自動按需查詢一次。
    if (widget.account.resetCredits == null) {
      unawaited(_reload());
    }
  }

  @override
  void dispose() {
    _armTimer?.cancel();
    super.dispose();
  }

  void _requestConfirm(String key, String title) {
    _armTimer?.cancel();
    setState(() {
      _confirmCreditId = key;
      _confirmTitle = title;
      _confirmArmed = false;
      _feedback = null;
    });
    _armTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted && _confirmCreditId == key) {
        setState(() => _confirmArmed = true);
      }
    });
  }

  void _cancelConfirm() {
    _armTimer?.cancel();
    _armTimer = null;
    setState(() {
      _confirmCreditId = null;
      _confirmTitle = null;
      _confirmArmed = false;
    });
  }

  Future<void> _reload() async {
    if (_loading || _redeeming) return;
    setState(() {
      _loading = true;
      _feedback = null;
    });
    try {
      await widget.store.fetchAccountResets(widget.account.id);
    } on Object catch (err) {
      if (!mounted) return;
      setState(() {
        _feedback = err is ApiError ? err.message : '$err';
        _feedbackTone = MetricTone.destructive;
      });
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _confirmUse() async {
    if (_redeeming || !_confirmArmed || _confirmCreditId == null) return;
    _armTimer?.cancel();
    _armTimer = null;
    final targetId = _confirmCreditId!;
    setState(() {
      _redeeming = true;
      _feedback = null;
    });
    try {
      final result = await widget.store.useAccountReset(
        widget.account.id,
        creditId: targetId == _autoCreditKey || targetId.isEmpty ? null : targetId,
      );
      if (!mounted) return;
      final left = result.resets?.available;
      final (msg, tone) = switch (result.outcome) {
        ResetOutcome.reset => ('已重置额度${left != null ? '，剩余 $left 张' : ''}。正在刷新账号池额度。', MetricTone.success),
        ResetOutcome.nothingToReset => ('当前额度无需重置，未消耗重置卡。', MetricTone.warning),
        ResetOutcome.noCredit => ('该重置卡已不可用，请重新查询。', MetricTone.warning),
        ResetOutcome.alreadyRedeemed => ('该重置卡已使用。', MetricTone.neutral),
        null => (result.message.isNotEmpty ? result.message : '已完成重置请求。', MetricTone.neutral),
      };
      setState(() {
        _confirmCreditId = null;
        _confirmTitle = null;
        _confirmArmed = false;
        _feedback = msg;
        _feedbackTone = tone;
      });
    } on Object catch (err) {
      if (!mounted) return;
      setState(() {
        _feedback = err is ApiError ? err.message : '$err';
        _feedbackTone = MetricTone.destructive;
      });
    } finally {
      if (mounted) {
        setState(() => _redeeming = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final resets = widget.account.resetCredits;
    final available = resets?.available ?? 0;
    final credits = resets?.credits ?? const <ResetCredit>[];
    final extraAuto = available > credits.length ? available - credits.length : 0;

    return Container(
      padding: EdgeInsets.all(8 * k),
      decoration: BoxDecoration(
        color: mix(c.muted, 0.55, c.surface, space: MixSpace.oklab),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          // 頂列：可用摘要 + 單帳號重查鈕。
          Row(
            spacing: 6 * k,
            children: [
              Expanded(
                child: Text(
                  resets == null ? '重置卡' : resetsSummary(resets),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(10.6786, height: 15, weight: FontWeight.w600, color: c.fg),
                ),
              ),
              _MiniTextButton(
                label: _loading ? '查询中…' : '重新查询',
                icon: TapIcon.refreshCw,
                busy: _loading,
                disabled: _loading || _redeeming,
                onTap: _reload,
              ),
            ],
          ),

          if (_loading && resets == null)
            Row(
              spacing: 6 * k,
              children: [
                Spinner(size: 11 * k, color: c.mutedFg),
                Text('正在查询重置卡…', style: TapText.sans(10.2143, height: 14.5, color: c.mutedFg)),
              ],
            )
          else if (credits.isNotEmpty || extraAuto > 0)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 5 * k,
              children: [
                for (final (idx, credit) in credits.indexed) ...[
                  Builder(
                    builder: (context) {
                      final info = creditText(credit, idx, widget.now);
                      final expiry = _creditExpiryInfo(credit.expiresAt, widget.now);
                      final granted = credit.grantedAt != null
                          ? DateTime.fromMillisecondsSinceEpoch(credit.grantedAt! * 1000)
                          : null;
                      final meta = [
                        if (credit.description != null &&
                            credit.description!.trim().isNotEmpty &&
                            credit.description!.trim() != info.title)
                          credit.description!.trim(),
                        if (granted != null) '${granted.month}/${granted.day} 获得',
                      ].join(' · ');
                      final key = credit.id.isNotEmpty ? credit.id : _autoCreditKey;
                      final selected = _confirmCreditId == key;
                      return _ResetCreditItem(
                        title: info.title,
                        expiryText: expiry.text,
                        expirySoon: expiry.soon,
                        meta: meta.isEmpty ? null : meta,
                        selected: selected,
                        disabled: _redeeming,
                        onRequestUse: () => _requestConfirm(key, info.title),
                      );
                    },
                  ),
                ],
                if (extraAuto > 0)
                  _ResetCreditItem(
                    title: credits.isEmpty ? '自动选择可用重置卡' : '其余 $extraAuto 张可用重置卡',
                    expiryText: '将自动使用最早到期的可用重置卡',
                    expirySoon: false,
                    selected: _confirmCreditId == _autoCreditKey,
                    disabled: _redeeming,
                    onRequestUse: () => _requestConfirm(_autoCreditKey, '自动选择的重置卡'),
                  ),
              ],
            )
          else if (resets != null)
            Text('该账号当前无可用重置卡。', style: TapText.sans(10.2143, height: 14.8, color: c.mutedFg)),

          // 二段式防誤觸確認條。
          if (_confirmCreditId != null)
            Container(
              padding: EdgeInsets.all(7.5 * k),
              decoration: BoxDecoration(
                color: mix(c.destructive, 0.08, c.surface, space: MixSpace.oklab),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                border: Border.all(color: c.destructive.withValues(alpha: 0.32)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 5 * k,
                    children: [
                      Padding(
                        padding: EdgeInsets.only(top: 1.5 * k),
                        child: TapIconView(TapIcon.triangleAlert, size: 12 * k, color: c.destructive),
                      ),
                      Expanded(
                        child: Text(
                          '确认使用「${_confirmTitle ?? '重置卡'}」？使用后将立即重置该账号额度，且此操作无法撤销。',
                          style: TapText.sans(10.2143, height: 14.8, color: c.fg),
                        ),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 6 * k,
                    children: [
                      _ActionPillButton(label: '取消', destructive: false, disabled: _redeeming, onTap: _cancelConfirm),
                      _ActionPillButton(
                        label: _redeeming ? '正在使用…' : '确认使用',
                        destructive: true,
                        busy: _redeeming,
                        disabled: _redeeming || !_confirmArmed,
                        onTap: _confirmUse,
                      ),
                    ],
                  ),
                ],
              ),
            ),

          // 查詢或核銷回饋條。
          if (_feedback != null && _feedback!.isNotEmpty)
            _ResetFeedbackBanner(message: _feedback!, tone: _feedbackTone),
        ],
      ),
    );
  }
}

class _ResetCreditItem extends StatelessWidget {
  const _ResetCreditItem({
    required this.title,
    required this.expiryText,
    required this.expirySoon,
    this.meta,
    required this.selected,
    required this.disabled,
    required this.onRequestUse,
  });

  final String title;
  final String expiryText;
  final bool expirySoon;
  final String? meta;
  final bool selected;
  final bool disabled;
  final VoidCallback onRequestUse;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final expiryColor = expirySoon ? c.destructive : c.fg2;
    final clockColor = expirySoon ? c.destructive : c.mutedFg;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 8.5 * k, vertical: 6.5 * k),
      decoration: BoxDecoration(
        color: selected ? mix(c.destructive, 0.06, c.surface, space: MixSpace.oklab) : c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: selected ? c.destructive.withValues(alpha: 0.38) : c.border.withValues(alpha: 0.85)),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2.5 * k,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(10.6786, height: 14.8, weight: FontWeight.w600, color: c.fg),
                ),
                Row(
                  spacing: 4 * k,
                  children: [
                    TapIconView(TapIcon.clock, size: 10.5 * k, color: clockColor),
                    Expanded(
                      child: Text(
                        expiryText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(
                          10.2143,
                          height: 14.2,
                          weight: expirySoon ? FontWeight.w600 : FontWeight.w500,
                          color: expiryColor,
                        ).copyWith(fontFeatures: metricTabular),
                      ),
                    ),
                  ],
                ),
                if (meta != null && meta!.isNotEmpty)
                  Text(
                    meta!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(9.6, height: 13.5, color: c.mutedFg).copyWith(fontFeatures: metricTabular),
                  ),
              ],
            ),
          ),
          _ActionPillButton(
            label: selected ? '待确认' : '使用',
            destructive: false,
            outlined: !selected,
            disabled: disabled || selected,
            onTap: onRequestUse,
          ),
        ],
      ),
    );
  }
}

class _ResetFeedbackBanner extends StatelessWidget {
  const _ResetFeedbackBanner({required this.message, required this.tone});

  final String message;
  final MetricTone tone;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final p = metricPalette(context);
    final k = cssPx(context);
    final (accent, fg, icon) = switch (tone) {
      MetricTone.success => (c.success, c.success, TapIcon.circleCheck),
      MetricTone.warning => (c.warning, p.warnText, TapIcon.triangleAlert),
      MetricTone.destructive => (c.destructive, c.destructive, TapIcon.circleAlert),
      _ => (c.mutedFg, c.fg2, TapIcon.circleAlert),
    };
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 5 * k),
      decoration: BoxDecoration(
        color: mix(accent, 0.10, c.surface, space: MixSpace.oklab),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 5 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 1.5 * k),
            child: TapIconView(icon, size: 11.5 * k, color: fg),
          ),
          Expanded(
            child: Text(message, style: TapText.sans(10.2143, height: 14.5, color: fg)),
          ),
        ],
      ),
    );
  }
}

class _MiniTextButton extends StatelessWidget {
  const _MiniTextButton({
    required this.label,
    required this.icon,
    required this.onTap,
    this.busy = false,
    this.disabled = false,
  });

  final String label;
  final TapIcon icon;
  final VoidCallback onTap;
  final bool busy;
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final fg = disabled ? c.mutedFg : c.fg2;
    return TouchHitPad(
      minWidth: 36,
      minHeight: 36,
      enabled: touch,
      child: FocusTap(
        onTap: disabled ? null : onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          button: true,
          enabled: !disabled,
          label: label,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: disabled ? null : onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 32 : 0),
              padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 4 * k),
              alignment: Alignment.center,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 3.5 * k,
                children: [
                  busy ? Spinner(size: 10 * k, color: c.mutedFg) : TapIconView(icon, size: 10.5 * k, color: fg),
                  Text(label, style: TapText.sans(10.2143, height: 14, color: fg)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ActionPillButton extends StatelessWidget {
  const _ActionPillButton({
    required this.label,
    required this.destructive,
    required this.onTap,
    this.outlined = false,
    this.busy = false,
    this.disabled = false,
  });

  final String label;
  final bool destructive;
  final bool outlined;
  final bool busy;
  final bool disabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final Color bg;
    final Color fg;
    final Color? border;
    if (destructive) {
      bg = disabled ? c.destructive.withValues(alpha: 0.55) : c.destructive;
      fg = c.brandFg;
      border = null;
    } else if (outlined) {
      bg = disabled ? c.muted : c.surface;
      fg = disabled ? c.mutedFg : c.fg;
      border = disabled ? c.border : c.borderStrong;
    } else {
      bg = c.muted.withValues(alpha: 0.85);
      fg = disabled ? c.mutedFg : c.fg2;
      border = null;
    }
    final touch = UiScale.touchOf(context);
    return TouchHitPad(
      minWidth: 36,
      minHeight: 36,
      enabled: touch,
      child: FocusTap(
        onTap: disabled ? null : onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          button: true,
          enabled: !disabled,
          label: label,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: disabled ? null : onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 32 : 0, minWidth: touch ? 44 : 0),
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: (touch ? 6 : 3.5) * k),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                border: border != null ? Border.all(color: border) : null,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4 * k,
                children: [
                  if (busy) Spinner(size: 10 * k, color: fg),
                  Text(
                    label,
                    style: TapText.sans(10.2143, height: 14, weight: FontWeight.w600, color: fg),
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

class _PrivacyIconButton extends StatelessWidget {
  const _PrivacyIconButton({required this.masked, required this.onTap});

  final bool masked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return TouchHitPad(
      minWidth: 36,
      minHeight: 36,
      enabled: touch,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          button: true,
          toggled: masked,
          label: masked ? '显示账号名' : '隐藏账号名',
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Container(
              width: (touch ? 28 : 24) * k,
              height: (touch ? 28 : 24) * k,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: masked ? c.surface : c.muted.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                border: masked ? Border.all(color: c.borderStrong) : null,
              ),
              child: TapIconView(masked ? TapIcon.eyeOff : TapIcon.eye, size: 12 * k, color: masked ? c.fg : c.fg2),
            ),
          ),
        ),
      ),
    );
  }
}

class _RefreshIconButton extends StatelessWidget {
  const _RefreshIconButton({required this.busy, required this.onTap});

  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return TouchHitPad(
      minWidth: 36,
      minHeight: 36,
      enabled: touch,
      child: FocusTap(
        onTap: busy ? null : onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          button: true,
          label: '刷新账号池额度',
          enabled: !busy,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: busy ? null : onTap,
            child: Container(
              width: (touch ? 28 : 24) * k,
              height: (touch ? 28 : 24) * k,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: c.muted.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: busy
                  ? Spinner(size: 11.5 * k, color: c.mutedFg)
                  : TapIconView(TapIcon.refreshCw, size: 12 * k, color: c.fg2),
            ),
          ),
        ),
      ),
    );
  }
}

class _ExpandToggle extends StatelessWidget {
  const _ExpandToggle({required this.expanded, required this.hiddenCount, required this.total, required this.onTap});

  final bool expanded;
  final int hiddenCount;
  final int total;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final label = expanded ? '收起账号明细' : '展开其余 $hiddenCount 个账号（共 $total 个）';
    return TouchHitPad(
      minWidth: 36,
      minHeight: 36,
      enabled: touch,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          button: true,
          label: label,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 36 : 0),
              padding: EdgeInsets.symmetric(vertical: 4 * k),
              alignment: Alignment.center,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4 * k,
                children: [
                  Text(
                    label,
                    style: TapText.sans(10.6786, height: 15, weight: FontWeight.w500, color: c.fg2),
                  ),
                  TapIconView(expanded ? TapIcon.chevronUp : TapIcon.chevronDown, size: 12 * k, color: c.fg2),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
