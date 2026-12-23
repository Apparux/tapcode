// 狀態列「本机」點開的一體式浮層：
// 去掉內層 BentoCard / KpiSparkCard 框中框，頂部統一標題列、主體直接繪製整台 CPU 與記憶體指標條＋迷你折線趨勢、
// 執行內核與本客戶端兩列資源占用，底部貼邊扁平動作列「各会话的占用」。85% 以上換成提醒色。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../logic/machine.dart';
import '../../platform/client_usage.dart';
import '../../theme/theme.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/metric_cards.dart';
import '../../ui/status_popover.dart';
import '../../ui/ui_scale.dart';

/// 最多保留幾筆取樣供 Sparkline 繪製即時趨勢。
const _historyLimit = 24;

class _MachineHistory {
  final cpu = <double>[];
  final mem = <double>[];

  void record(double cpuVal, double? memVal) {
    _push(cpu, cpuVal);
    if (memVal != null) _push(mem, memVal);
  }

  void _push(List<double> list, double value) {
    final clamped = value.isFinite ? value.clamp(0.0, 100.0) : 0.0;
    if (list.isNotEmpty && (list.last - clamped).abs() < 0.05) return;
    list.add(clamped);
    if (list.length > _historyLimit) list.removeAt(0);
  }
}

final _histories = <String, _MachineHistory>{};

/// 測試用：清除記憶體中的取樣歷史，確保截圖測試可重現。
@visibleForTesting
void clearMachineHistory() => _histories.clear();

class MachinePanel extends StatefulWidget {
  const MachinePanel({
    super.key,
    required this.label,
    required this.machine,
    required this.onDetail,
    this.onClientDetail,
    this.head = true,
    this.clientPollInterval = const Duration(seconds: 3),
  });

  /// 上面的標題列；在「更多」裡那一層用的是「‹ 更多」的返回列，不另寫。
  final bool head;

  final String label;
  final MachineSummary machine;

  /// 「各会话的占用」。
  final VoidCallback onDetail;

  /// 「客户端内存明细」（僅由會話頁狀態列浮層傳入，打開本客戶端即時記憶體明細面板）。
  final VoidCallback? onClientDetail;

  /// 浮層開著期間重新量測本客戶端占用的間隔（預設每 3 秒，關掉即停）。
  final Duration clientPollInterval;

  @override
  State<MachinePanel> createState() => _MachinePanelState();
}

class _MachinePanelState extends State<MachinePanel> {
  late final ClientUsageSampler _sampler;
  late ClientUsage _client;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _recordHistory();
    _sampler = createClientUsageSampler();
    _client = _sampler.sample();
    _startPolling();
  }

  @override
  void didUpdateWidget(covariant MachinePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.label != widget.label ||
        oldWidget.machine.at != widget.machine.at ||
        oldWidget.machine.cpu != widget.machine.cpu ||
        oldWidget.machine.memory != widget.machine.memory) {
      _recordHistory();
    }
    if (oldWidget.clientPollInterval != widget.clientPollInterval) {
      _timer?.cancel();
      _timer = null;
      _startPolling();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _timer = null;
    super.dispose();
  }

  void _recordHistory() {
    final cpu = widget.machine.cpu ?? 0;
    final memory = widget.machine.memory;
    final memShare = memory == null ? null : memoryShare(memory);
    _histories.putIfAbsent(widget.label, _MachineHistory.new).record(cpu, memShare);
  }

  void _startPolling() {
    if (!_client.cpuSupported && !_client.memorySupported) return;
    _timer = Timer.periodic(widget.clientPollInterval, (_) {
      if (!mounted) return;
      setState(() => _client = _sampler.sample());
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final p = metricPalette(context);
    final hPad = (touch ? 12 : 14) * k;
    final vPad = (touch ? 10 : 12) * k;
    final compactVPad = (touch ? 8 : 10) * k;
    final cpu = widget.machine.cpu ?? 0;
    final memory = widget.machine.memory;
    final memShare = memory == null ? null : memoryShare(memory);
    final history = _histories.putIfAbsent(widget.label, _MachineHistory.new);
    final cpuHigh = cpu >= machineHigh;
    final memHigh = (memShare ?? 0) >= machineHigh;
    final tapCode = widget.machine.tapCode;
    final showClient =
        !_client.cpuSupported || _client.cpu != null || _client.memory != null || _client.privateMemory != null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.head)
          PopUnifiedHeader(
            title: widget.label,
            trailing: widget.machine.cores != null
                ? Text(
                    '${widget.machine.cores} 核',
                    style: TapText.sans(
                      10.8,
                      height: 15.5,
                      weight: FontWeight.w500,
                      color: c.mutedFg,
                    ).copyWith(fontFeatures: metricTabular),
                  )
                : null,
          ),
        Padding(
          padding: EdgeInsets.symmetric(horizontal: hPad, vertical: vPad),
          child: _ResourceRow(
            icon: TapIcon.cpu,
            label: 'CPU',
            value: percentText(cpu),
            share: cpu,
            high: cpuHigh,
            accent: cpuHigh ? c.warning : c.brand,
            warnColor: p.warnText,
            series: List<double>.of(history.cpu),
            semanticsLabel: 'CPU ${percentText(cpu)}',
          ),
        ),
        if (memory != null) ...[
          const PopDivider(),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: hPad, vertical: vPad),
            child: _ResourceRow(
              icon: TapIcon.hardDrive,
              label: '内存',
              value: '${memoryText(memory.used)} / ${memoryText(memory.total)}',
              secondary: percentText(memShare!),
              share: memShare,
              high: memHigh,
              accent: memHigh ? c.warning : c.success,
              warnColor: p.warnText,
              series: List<double>.of(history.mem),
              semanticsLabel: '内存 ${percentText(memShare)}',
            ),
          ),
        ],
        if (tapCode != null) ...[
          const PopDivider(),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: hPad, vertical: compactVPad),
            child: _KernelRow(tapCode: tapCode, warnColor: p.warnText),
          ),
        ],
        if (showClient) ...[
          const PopDivider(),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: hPad, vertical: compactVPad),
            child: _ClientRow(usage: _client, warnColor: p.warnText),
          ),
        ],
        PopAction(flush: true, first: true, icon: TapIcon.cpu, label: '各会话的占用', more: true, onTap: widget.onDetail),
        if (widget.onClientDetail != null)
          PopAction(
            flush: true,
            first: true,
            icon: TapIcon.appWindow,
            label: '客户端内存明细',
            more: true,
            onTap: widget.onClientDetail,
          ),
      ],
    );
  }
}

class _KernelRow extends StatelessWidget {
  const _KernelRow({required this.tapCode, required this.warnColor});

  final ({double cpu, double memory}) tapCode;
  final Color warnColor;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final titleSize = touch ? 11.4 : 11.8;
    final subSize = touch ? 10.6 : 11.0;
    final cpuText = percentText(tapCode.cpu);
    final memText = memoryText(tapCode.memory);
    final cpuHigh = tapCode.cpu >= machineHigh;
    final mutedStyle = TapText.sans(subSize, height: 16.5, color: c.mutedFg).copyWith(fontFeatures: metricTabular);
    final valueStyle = TapText.sans(
      titleSize,
      height: 16.5,
      weight: FontWeight.w600,
      color: c.fg,
    ).copyWith(fontFeatures: metricTabular);
    final cpuStyle = cpuHigh ? valueStyle.copyWith(color: warnColor) : valueStyle;

    return Semantics(
      key: const ValueKey('machine-panel-kernel'),
      container: true,
      label: '执行内核 CPU $cpuText · $memText',
      excludeSemantics: true,
      child: Row(
        spacing: 6 * k,
        children: [
          TapIconView(TapIcon.server, size: 12.5 * k, color: c.mutedFg),
          Text(
            '执行内核',
            maxLines: 1,
            softWrap: false,
            style: TapText.sans(titleSize, height: 16.5, weight: FontWeight.w500, color: c.fg),
          ),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: 'CPU ', style: mutedStyle),
                  TextSpan(text: cpuText, style: cpuStyle),
                  TextSpan(text: ' · ', style: mutedStyle),
                  TextSpan(text: memText, style: valueStyle),
                ],
              ),
              textAlign: TextAlign.right,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

class _ClientRow extends StatelessWidget {
  const _ClientRow({required this.usage, required this.warnColor});

  final ClientUsage usage;
  final Color warnColor;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final titleSize = touch ? 11.4 : 11.8;
    final subSize = touch ? 10.6 : 11.0;
    final mutedStyle = TapText.sans(subSize, height: 15.5, color: c.mutedFg).copyWith(fontFeatures: metricTabular);
    final valueStyle = TapText.sans(
      subSize,
      height: 15.5,
      weight: FontWeight.w600,
      color: c.fg,
    ).copyWith(fontFeatures: metricTabular);

    if (usage.cpuSupported) {
      final cpu = usage.cpu;
      final mem = usage.memory;
      final priv = usage.privateMemory;
      final cpuText = cpu == null ? null : percentText(cpu);
      final memText = mem == null ? null : memoryText(mem);
      final privText = priv == null ? null : memoryText(priv);
      final cpuHigh = cpu != null && cpu >= machineHigh;
      final hasMem = privText != null || memText != null;
      final spans = <InlineSpan>[
        if (cpuText != null) ...[
          TextSpan(text: 'CPU ', style: mutedStyle),
          TextSpan(
            text: cpuText,
            style: cpuHigh ? valueStyle.copyWith(color: warnColor) : valueStyle,
          ),
        ],
        if (cpuText != null && hasMem) TextSpan(text: ' · ', style: mutedStyle),
        if (privText != null) ...[
          TextSpan(text: '专用 ', style: mutedStyle),
          TextSpan(text: privText, style: valueStyle),
          if (memText != null) TextSpan(text: '（驻留 $memText）', style: mutedStyle),
        ] else if (memText != null) ...[
          TextSpan(text: '内存 ', style: mutedStyle),
          TextSpan(text: memText, style: valueStyle),
        ],
      ];
      final memSummary = privText != null
          ? (memText != null ? '专用 $privText（驻留 $memText）' : '专用 $privText')
          : (memText != null ? '内存 $memText' : null);
      final summaryParts = [if (cpuText != null) 'CPU $cpuText', ?memSummary];
      return Semantics(
        key: const ValueKey('machine-panel-client'),
        container: true,
        label: '本客户端 当前设备 ${summaryParts.join(' · ')}',
        excludeSemantics: true,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4 * k,
          children: [
            Row(
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.appWindow, size: 12.5 * k, color: c.mutedFg),
                Expanded(
                  child: Text(
                    '本客户端',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(titleSize, height: 16.5, weight: FontWeight.w500, color: c.fg),
                  ),
                ),
                Text('当前设备', maxLines: 1, softWrap: false, style: mutedStyle),
              ],
            ),
            Text.rich(TextSpan(children: spans), maxLines: 1, overflow: TextOverflow.ellipsis),
          ],
        ),
      );
    }

    final heapText = usage.memory != null ? memoryText(usage.memory!) : '浏览器不提供';
    final heapAvailable = usage.memory != null;
    return Semantics(
      key: const ValueKey('machine-panel-client'),
      container: true,
      label: '本客户端 当前设备 CPU 浏览器不提供，页面内存（JS 堆） $heapText',
      excludeSemantics: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              TapIconView(TapIcon.appWindow, size: 12.5 * k, color: c.mutedFg),
              Expanded(
                child: Text(
                  '本客户端',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(titleSize, height: 16.5, weight: FontWeight.w500, color: c.fg),
                ),
              ),
              Text('当前设备', maxLines: 1, softWrap: false, style: mutedStyle),
            ],
          ),
          _ClientMetricLine(label: 'CPU', value: '浏览器不提供', labelStyle: mutedStyle, valueStyle: mutedStyle),
          _ClientMetricLine(
            label: '页面内存（JS 堆）',
            value: heapText,
            labelStyle: mutedStyle,
            valueStyle: heapAvailable ? valueStyle : mutedStyle,
          ),
        ],
      ),
    );
  }
}

class _ClientMetricLine extends StatelessWidget {
  const _ClientMetricLine({
    required this.label,
    required this.value,
    required this.labelStyle,
    required this.valueStyle,
  });

  final String label;
  final String value;
  final TextStyle labelStyle;
  final TextStyle valueStyle;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Row(
      spacing: 8 * k,
      children: [
        Expanded(
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: labelStyle),
        ),
        Text(value, maxLines: 1, softWrap: false, style: valueStyle),
      ],
    );
  }
}

class _ResourceRow extends StatelessWidget {
  const _ResourceRow({
    required this.icon,
    required this.label,
    required this.value,
    this.secondary,
    required this.share,
    required this.high,
    required this.accent,
    required this.warnColor,
    required this.series,
    required this.semanticsLabel,
  });

  final TapIcon icon;
  final String label;
  final String value;
  final String? secondary;
  final double share;
  final bool high;
  final Color accent;
  final Color warnColor;
  final List<double> series;
  final String semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return Semantics(
      container: true,
      label: semanticsLabel,
      excludeSemantics: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              TapIconView(icon, size: 12.5 * k, color: c.mutedFg),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(touch ? 11.4 : 11.8, height: 16.5, weight: FontWeight.w500, color: c.fg),
                ),
              ),
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: value,
                      style: TapText.sans(
                        touch ? 11.4 : 11.8,
                        height: 16.5,
                        weight: FontWeight.w600,
                        color: high ? warnColor : c.fg,
                      ).copyWith(fontFeatures: metricTabular),
                    ),
                    if (secondary != null)
                      TextSpan(
                        text: ' · $secondary',
                        style: TapText.sans(
                          touch ? 10.6 : 11.0,
                          height: 16.5,
                          color: high ? warnColor : c.mutedFg,
                        ).copyWith(fontFeatures: metricTabular),
                      ),
                  ],
                ),
                maxLines: 1,
                softWrap: false,
              ),
            ],
          ),
          SegmentedBar(
            segments: [BarSegment(key: label, value: share, color: accent)],
            total: 100,
            height: touch ? 6.0 : 6.5,
          ),
          if (series.length >= 2) Sparkline(values: series, color: accent, maxValue: 100, height: touch ? 14 : 16),
        ],
      ),
    );
  }
}

/// 單條水平用量（供外部需要單列呈現時複用）：名稱、補充小字、大號百分比與細進度條。
class Meter extends StatelessWidget {
  const Meter({super.key, required this.label, required this.value, this.detail});

  final String label;
  final double value;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final high = value >= machineHigh;
    final text = percentText(value);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 5 * k,
      children: [
        Row(
          spacing: 6 * k,
          children: [
            Text(
              label,
              style: TapText.sans(11.1429, height: 15.5, weight: FontWeight.w500, color: c.mutedFg),
            ),
            if (detail != null)
              Expanded(
                child: Text(
                  detail!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TapText.sans(10.6786, height: 15.5, color: c.mutedFg).copyWith(fontFeatures: metricTabular),
                ),
              ),
          ],
        ),
        PercentBarRow(
          percent: value.round(),
          warn: high,
          size: 18,
          bar: SegmentedBar(
            segments: [BarSegment(key: label, value: value, color: high ? c.warning : c.brand)],
            total: 100,
            height: 6.5,
            semanticsLabel: '$label $text',
          ),
        ),
      ],
    );
  }
}
