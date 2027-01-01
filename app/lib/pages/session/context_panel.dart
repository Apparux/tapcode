// 上下文（狀態列點開的一體式浮層）：
// 頂部統一標題列「会话上下文」+ 右側等寬總量（如 `152K / 1M`），
// 主體為大號粗體百分比與多色細隙分段條並排、緊湊 2×2 圓點圖例（含空心「剩余可用」），
// 中段為「当前会话上下文上限」分段選擇列（自动 <原生> / 200K / 500K / 1M），
// 底部為貼邊扁平動作列（「压缩上下文…」右側 `/compact`，以及 CLI 明細入口）。
import 'package:flutter/widgets.dart';

import '../../cli/index.dart';
import '../../logic/context_detail.dart';
import '../../logic/usage.dart';
import '../../theme/theme.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart';
import '../../ui/status_popover.dart';
import '../../ui/ui_scale.dart';

class ContextPanel extends StatelessWidget {
  const ContextPanel({
    super.key,
    required this.detail,
    required this.agent,
    required this.canAct,
    required this.onCompact,
    required this.onDetails,
    this.readOnly = false,
    this.sessionContextWindow,
    this.nativeWindow,
    this.updatingLimit = false,
    this.limitDisabled = false,
    this.onSetContextWindow,
  });

  final ContextDetail detail;
  final String agent;

  /// 能輸入時才能到終端看明細（會送出命令）。
  final bool canAct;

  /// 非控制端唯讀查看：保留完整用量視覺與資訊，僅停用寫入型動作。
  final bool readOnly;

  /// 把 /compact 放進輸入卡，讓你補上要保留的重點再送出。
  final VoidCallback onCompact;

  /// 到終端看 CLI 自己的上下文明細（Claude Code 的 /context、Codex 的 /status）。
  final VoidCallback onDetails;

  /// 單會話自訂上下文上限；`null` 代表使用「自动」。
  final int? sessionContextWindow;

  /// 該會話的原生上下文視窗大小，用於顯示「自动 1M」「自动 200K」等標籤。
  final int? nativeWindow;

  /// 切換上限請求進行中。
  final bool updatingLimit;

  /// 離線或執行中會話未取得輸入權時禁用分段選擇。
  final bool limitDisabled;

  /// 點擊「当前会话上下文上限」分段按鈕；傳 `null` 表示改回自動。
  final ValueChanged<int?>? onSetContextWindow;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final p = metricPalette(context);
    final percent = detail.percent;
    final tokens = detail.tokens;
    final window = detail.window;
    final parts = detail.parts;
    final free = window - tokens > 0 ? window - tokens : 0;
    final high = percent >= 80;
    final hPad = (touch ? 12 : 14) * k;
    final tiny = TapText.sans(touch ? 10.2 : 10.5, height: 15.0, color: c.mutedFg);
    final cli = cliOf(agent);
    final context_ = cli?.context;

    final segments = parts != null && !high
        ? [
            BarSegment(key: 'cacheRead', value: parts.cacheRead.toDouble(), color: p.cacheRead),
            BarSegment(key: 'cacheWrite', value: parts.cacheWrite.toDouble(), color: p.cacheWrite),
            BarSegment(key: 'input', value: parts.input.toDouble(), color: p.input),
          ]
        : [BarSegment(key: 'used', value: tokens.toDouble(), color: high ? c.warning : p.cacheRead)];

    final autoNative = nativeWindow ?? (sessionContextWindow == null ? window : null);
    final autoLabel = autoNative != null && autoNative > 0 ? '自动 ${formatContextWindow(autoNative)}' : '自动';

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PopUnifiedHeader(
          title: '会话上下文',
          trailing: Text(
            '${formatTokens(tokens)} / ${formatTokens(window)}',
            maxLines: 1,
            softWrap: false,
            style: TapText.mono(
              touch ? 10.8 : 11.2,
              height: 16.0,
              weight: FontWeight.w500,
              color: c.mutedFg,
            ).copyWith(fontFeatures: metricTabular),
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, (touch ? 10 : 12) * k, hPad, (touch ? 10 : 12) * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: (touch ? 8 : 10) * k,
            children: [
              PercentBarRow(
                percent: percent,
                warn: high,
                size: touch ? 21 : 23,
                bar: SegmentedBar(
                  segments: segments,
                  total: window.toDouble(),
                  height: touch ? 6.5 : 7.5,
                  semanticsLabel: '上下文已用 $percent%',
                ),
              ),
              if (parts != null)
                LegendGrid(
                  compact: true,
                  items: [
                    LegendItem(
                      key: 'cacheRead',
                      label: '缓存读取',
                      value: formatCount(parts.cacheRead),
                      color: p.cacheRead,
                      circle: true,
                    ),
                    LegendItem(
                      key: 'cacheWrite',
                      label: '缓存写入',
                      value: formatCount(parts.cacheWrite),
                      color: p.cacheWrite,
                      circle: true,
                    ),
                    LegendItem(
                      key: 'input',
                      label: '新输入',
                      value: formatCount(parts.input),
                      color: p.input,
                      circle: true,
                    ),
                    LegendItem(
                      key: 'free',
                      label: '剩余可用',
                      value: formatTokens(free),
                      color: c.borderStrong,
                      circle: true,
                      hollow: true,
                    ),
                  ],
                )
              else
                Text(
                  '${formatTokens(tokens)} / ${formatTokens(window)} tokens · 剩余可用 ${formatTokens(free)}',
                  style: tiny.copyWith(fontFeatures: metricTabular),
                ),
            ],
          ),
        ),
        if (onSetContextWindow != null) ...[
          const PopDivider(),
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, (touch ? 9 : 10) * k, hPad, (touch ? 10 : 12) * k),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: (touch ? 6 : 7) * k,
              children: [
                Text(
                  '当前会话上下文上限',
                  style: TapText.sans(touch ? 10.6 : 11.0, height: 15.5, weight: FontWeight.w500, color: c.mutedFg),
                ),
                _ContextLimitSegmented(
                  autoLabel: autoLabel,
                  value: sessionContextWindow,
                  disabled: updatingLimit || limitDisabled || readOnly,
                  onSelect: onSetContextWindow!,
                ),
                if (cli?.notes.contextLimit case final limitNote?) Text(limitNote, style: tiny),
              ],
            ),
          ),
        ],
        if (readOnly)
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 8 * k),
            child: Text('当前设备仅可查看上下文，切换至本机输入后可执行压缩或调整上限。', style: tiny),
          ),
        PopAction(
          flush: true,
          first: true,
          icon: TapIcon.shrink,
          label: '压缩上下文…',
          trailing: '/compact',
          trailingMono: true,
          onTap: readOnly ? null : onCompact,
          iconSize: 14,
        ),
        if (context_ != null)
          PopAction(
            flush: true,
            icon: TapIcon.squareTerminal,
            label: context_.label,
            onTap: canAct && !readOnly ? onDetails : null,
            iconSize: 14,
          ),
      ],
    );
  }
}

class _ContextLimitSegmented extends StatelessWidget {
  const _ContextLimitSegmented({
    required this.autoLabel,
    required this.value,
    required this.disabled,
    required this.onSelect,
  });

  final String autoLabel;
  final int? value;
  final bool disabled;
  final ValueChanged<int?> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final current = value != null && value! > 0 ? value : null;
    final items = <(int?, String)>[
      (null, autoLabel),
      for (final preset in contextWindowPresets) (preset, formatContextWindow(preset)),
      if (current != null && !contextWindowPresets.contains(current)) (current, formatContextWindow(current)),
    ];
    return AnimatedOpacity(
      duration: TapMotion.fast,
      opacity: disabled ? 0.55 : 1,
      child: Container(
        padding: EdgeInsets.all(2.5 * k),
        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
        child: Row(
          spacing: 2 * k,
          children: [
            for (final (limit, label) in items)
              Expanded(
                flex: limit == null ? 13 : 10,
                child: _ContextLimitSegment(
                  key: ValueKey('context-limit-${limit ?? 'auto'}'),
                  label: label,
                  active: current == limit,
                  disabled: disabled,
                  touch: touch,
                  onTap: () {
                    if (!disabled && current != limit) onSelect(limit);
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ContextLimitSegment extends StatefulWidget {
  const _ContextLimitSegment({
    super.key,
    required this.label,
    required this.active,
    required this.disabled,
    required this.touch,
    required this.onTap,
  });

  final String label;
  final bool active;
  final bool disabled;
  final bool touch;
  final VoidCallback onTap;

  @override
  State<_ContextLimitSegment> createState() => _ContextLimitSegmentState();
}

class _ContextLimitSegmentState extends State<_ContextLimitSegment> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final bg = widget.active
        ? (theme.dark ? c.borderStrong : c.panelBg)
        : (!widget.touch && _over && !widget.disabled ? c.panelBg.withValues(alpha: 0.45) : null);
    final radius = innerRadius(TapSizes.radiusSm * k, 2 * k);
    return FocusTap(
      onTap: widget.disabled ? null : widget.onTap,
      radius: radius,
      unit: k,
      child: Semantics(
        button: true,
        selected: widget.active,
        enabled: !widget.disabled,
        label: widget.label,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: widget.disabled ? MouseCursor.defer : SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.disabled ? null : widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: (widget.touch ? 28 : 26) * k),
              padding: EdgeInsets.symmetric(horizontal: 4 * k),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(radius),
                boxShadow: widget.active
                    ? [
                        BoxShadow(
                          color: theme.dark ? const Color(0x4d000000) : const Color(0x14141413),
                          blurRadius: 2 * k,
                          offset: Offset(0, 0.5 * k),
                        ),
                      ]
                    : null,
              ),
              child: Text(
                widget.label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(
                  widget.touch ? 10.6 : 10.8,
                  height: 15.0,
                  weight: widget.active ? FontWeight.w600 : FontWeight.w500,
                  color: widget.active ? c.fg : c.mutedFg,
                ).copyWith(fontFeatures: metricTabular),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
