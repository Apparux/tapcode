// 會話對話時間軸內的記憶體保護系統卡片：
// 只呈現系統事件與詳情，不偽造原生逐字稿、不向終端鍵入、不自動送出新模型回合。
// 「将说明加入草稿」由持有輸入權的使用者決定是否加入輸入框與送出。
import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../logic/machine.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone, metricTabular;
import '../../ui/ui_scale.dart' show UiScale, desktopPx;

/// 顯示單一記憶體保護事故的會話系統卡片。
/// 同一 [MemoryGuardIncident.incidentId] 更新時沿用同一個元件實例，展開狀態保留。
class MemoryGuardCard extends StatefulWidget {
  const MemoryGuardCard({
    super.key,
    required this.incident,
    required this.running,
    required this.canInput,
    required this.online,
    this.onAddToDraft,
    this.initiallyExpanded = false,
    this.now,
  });

  final MemoryGuardIncident incident;

  /// 所屬會話是否仍在運行（已結束時沒有輸入卡，不提供加入草稿）。
  final bool running;

  /// 本裝置目前是否持有輸入權且在線、運行中（無輸入權時停用按鈕並提示）。
  final bool canInput;

  /// 會話串流目前是否在線。
  final bool online;

  /// 點擊「将说明加入草稿」的回呼，傳入要追加進草稿的純文字說明（不自動送出）。
  final ValueChanged<String>? onAddToDraft;

  /// 測試或預覽需要預設展開時使用。
  final bool initiallyExpanded;

  /// 測試用的現在時間。
  final DateTime? now;

  @override
  State<MemoryGuardCard> createState() => _MemoryGuardCardState();
}

class _MemoryGuardCardState extends State<MemoryGuardCard> {
  late bool _expanded = widget.initiallyExpanded;

  (TapIcon icon, MetricTone tone, String tag) _visualFor(MemoryGuardIncidentOutcome outcome) => switch (outcome) {
    MemoryGuardIncidentOutcome.killed => (TapIcon.shieldCheck, MetricTone.success, '已结束'),
    MemoryGuardIncidentOutcome.signaled => (TapIcon.timer, MetricTone.warning, '待确认'),
    MemoryGuardIncidentOutcome.failed => (TapIcon.triangleAlert, MetricTone.destructive, '未成功'),
    MemoryGuardIncidentOutcome.noCandidate => (TapIcon.circleAlert, MetricTone.warning, '未找到'),
    MemoryGuardIncidentOutcome.notifyOnly => (TapIcon.bell, MetricTone.brand, '仅提醒'),
    MemoryGuardIncidentOutcome.unknown => (TapIcon.shieldQuestion, MetricTone.neutral, '系统通知'),
  };

  Color _accentOf(TapColors c, MetricTone tone) => switch (tone) {
    MetricTone.success => c.success,
    MetricTone.warning => c.warning,
    MetricTone.destructive => c.destructive,
    MetricTone.brand => c.brand,
    MetricTone.neutral => c.mutedFg,
  };

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final incident = widget.incident;
    final (icon, tone, tag) = _visualFor(incident.outcome);
    final accent = _accentOf(c, tone);
    final borderColor = mix(accent, theme.dark ? 0.42 : 0.32, c.border, space: MixSpace.oklab);
    final headerBg = mix(accent, theme.dark ? 0.14 : 0.08, c.surface, space: MixSpace.oklab);
    final accentFg = mix(accent, theme.dark ? 0.88 : 0.72, c.fg, space: MixSpace.oklab);
    final now = widget.now ?? clock.now();
    final timeText = formatMemoryGuardTime(incident.updatedAt ?? incident.at, now: now);
    final headline = memoryGuardIncidentHeadline(incident);
    final draftText = memoryGuardIncidentDraftText(incident);
    // 寫入本地草稿不涉及終端傳送，不受離線或非輸入權鎖定。
    final allowAdd = widget.running && widget.onAddToDraft != null;

    return Semantics(
      container: true,
      label: '内存保护：$headline',
      child: Container(
        margin: EdgeInsets.symmetric(vertical: 4 * k),
        decoration: BoxDecoration(
          color: c.surface,
          border: Border.all(color: borderColor, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 卡片頂欄：圖示、名稱、結果徽章與時間。
            Container(
              padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
              decoration: BoxDecoration(
                color: headerBg,
                border: Border(
                  bottom: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  TapIconView(icon, size: 15 * k, color: accentFg),
                  Text(
                    '内存保护',
                    style: TapText.sans(12.2, height: 17, weight: FontWeight.w600, color: c.fg),
                  ),
                  MetricPill(text: tag, tone: tone, compact: true),
                  const Spacer(),
                  Text(
                    timeText,
                    style: TapText.mono(11.1429, height: 16, color: c.mutedFg).copyWith(fontFeatures: metricTabular),
                  ),
                ],
              ),
            ),
            // 卡片主體：第 4 節規定主文案、可展開詳情、加入草稿操作。
            Padding(
              padding: EdgeInsets.fromLTRB(12 * k, 10 * k, 12 * k, 10 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  Text(headline, style: TapText.sans(13, height: 19.5, color: c.fg)),
                  if (_expanded) _DetailBlock(incident: incident, now: now),
                  Wrap(
                    spacing: 8 * k,
                    runSpacing: 6 * k,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      _ToggleDetailButton(expanded: _expanded, onTap: () => setState(() => _expanded = !_expanded)),
                      if (widget.running)
                        TapButton(
                          label: '将说明加入草稿',
                          small: true,
                          onPressed: allowAdd ? () => widget.onAddToDraft!(draftText) : null,
                        ),
                    ],
                  ),
                  if (widget.running && !widget.canInput)
                    Text(
                      widget.online ? '说明将暂存于本地草稿，获取输入权后可发送。' : '说明将暂存于本地草稿，恢复连接后可发送。',
                      style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ToggleDetailButton extends StatelessWidget {
  const _ToggleDetailButton({required this.expanded, required this.onTap});

  final bool expanded;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final label = expanded ? '收起详情' : '查看详情';
    return TouchHitPad(
      minHeight: touch ? 38 : 0,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          button: true,
          label: label,
          onTap: onTap,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 34 : 30 * desktopPx),
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
              decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4 * k,
                children: [
                  TapIconView(expanded ? TapIcon.chevronDown : TapIcon.chevronRight, size: 13 * k, color: c.fg2),
                  Text(
                    label,
                    style: TapText.sans(11.6, height: 16, weight: FontWeight.w500, color: c.fg2),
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

class _DetailBlock extends StatelessWidget {
  const _DetailBlock({required this.incident, required this.now});

  final MemoryGuardIncident incident;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final rows = <(String, String, bool)>[
      ('时间', formatMemoryGuardTime(incident.updatedAt ?? incident.at, now: now), true),
      if (incident.sessionTitle != null && incident.sessionTitle!.isNotEmpty) ('会话', incident.sessionTitle!, false),
      if (incident.processName != null && incident.processName!.isNotEmpty) ('程序短名', incident.processName!, true),
      if (incident.rssBytes != null && incident.rssBytes! > 0) ('占用内存', memoryText(incident.rssBytes!), true),
      ('触发水位', memoryGuardIncidentTriggerText(incident), false),
      ('采用动作', memoryGuardIncidentActionLabel(incident), false),
    ];

    return Container(
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          for (final (label, value, mono) in rows)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 10 * k,
              children: [
                SizedBox(
                  width: 60 * k,
                  child: Text(label, style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
                ),
                Expanded(
                  child: Text(
                    value,
                    style:
                        (mono
                                ? TapText.mono(11.1429, height: 16.5, color: c.fg)
                                : TapText.sans(11.4, height: 16.5, color: c.fg))
                            .copyWith(fontFeatures: metricTabular),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}
