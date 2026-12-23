// 「详情」的「用量与上下文」那一段。對應 web/src/DetailsPanel.tsx 的 Usage、Composition、StackBar、Meters、ModelBreakdown、
// TurnChart、Activities 與 details.css 的 .details-block、.details-hero、.details-legend、.details-meters、.details-models、
// .details-readout、.details-plot、.details-tools：
// - 估算花费（大數字，單位小一號）、旁邊是 token 總數與快取命中率，下面一行是輪數、累計與平均用時、回覆次數；再下面是組成的
//   細長條與圖例（點一列標出那一段；查得到價格時可以切換看花費或 token）。
// - 上下文与额度：每一項一列（名稱、用了多少或什麼時候重置、百分比），下面一條細進度條；80% 以上換成警告色。
// - 按模型：名稱、佔比的細條、花費，下一行是佔比、回覆次數與 token。
// - 每轮花费／每轮用时（最近 30 輪的長條圖）：點或拖過選一輪，上面的讀出列寫那一輪的數字、時刻與提問；滑鼠點長條或讀出列的
//   「定位」跳到對話裡的那一輪。
// - 活动：各種工具用了幾次（細長條，由多到少），右上角是改了幾個檔案與增刪行數。
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/context_detail.dart' show ContextDetail;
import '../../logic/details.dart';
import '../../logic/limits.dart' show LimitGroup, groupByLimitKind, limitGroupInfo;
import '../../logic/transcript.dart' show duration, turnModel;
import '../../logic/usage.dart';
import '../../state/cpa_quota.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TouchHitPad, mix;
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/menu_focus.dart' show FocusRing;
import '../../ui/swipe_yield.dart';
import '../../ui/metric_cards.dart';
import '../../ui/ui_scale.dart';
import 'cpa_pool_card.dart';

const _clear = Color(0x00000000);

/// details.css 的顏色（淺色、深色各一組）。
({
  Color input,
  Color cacheRead,
  Color cacheWrite,
  Color output,
  Color bar,
  Color live,
  Color pick,
  Color track,
  Color warn,
})
_palette(BuildContext context) {
  final theme = TapTheme.of(context);
  final c = theme.colors;
  final dark = theme.dark;
  Color lab(Color a, double share, Color b) => mix(a, share, b, space: MixSpace.oklab);
  return (
    input: lab(c.brand, dark ? 0.40 : 0.30, c.surface),
    cacheRead: c.brand,
    cacheWrite: lab(c.brand, dark ? 0.66 : 0.60, c.surface),
    output: c.mutedFg,
    bar: lab(c.brand, dark ? 0.52 : 0.38, c.surface),
    live: lab(c.brand, dark ? 0.26 : 0.18, c.surface),
    pick: lab(c.brand, dark ? 0.11 : 0.07, _clear),
    track: lab(c.fg, dark ? 0.12 : 0.08, _clear),
    warn: lab(c.warning, 0.75, c.fg),
  );
}

Color _partColor(BuildContext context, String key) => metricPartColor(context, key);

/// 小區塊的標題（`.details-label`）：可帶小圖示的淡色小字。
class _Label extends StatelessWidget {
  const _Label(this.text, {this.icon});

  final String text;
  final TapIcon? icon;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final label = Text(
      text,
      style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg),
    );
    if (icon == null) return label;
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 5 * k,
      children: [
        TapIconView(icon!, size: 12.5 * k, color: c.mutedFg),
        label,
      ],
    );
  }
}

/// 有右邊東西的小標題（`.details-section-head`）：至少 22u 高、標題與右邊都上下置中，下面留 10。
class _SectionHead extends StatelessWidget {
  const _SectionHead({required this.title, this.icon, this.trailing});

  final String title;
  final TapIcon? icon;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.only(bottom: 10 * k),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 22 * 13 / 14),
        child: Row(
          children: [
            _Label(title, icon: icon),
            const Spacer(),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

/// 以圓點分隔的一行（`.details-dots`）：點 3 見方，左右各 7。
class _Dots extends StatelessWidget {
  const _Dots(this.parts, {required this.style});

  final List<String> parts;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Wrap(
      runSpacing: 4 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final (index, part) in parts.indexed) ...[
          if (index > 0)
            Container(
              width: 3 * k,
              height: 3 * k,
              margin: EdgeInsets.symmetric(horizontal: 7 * k),
              decoration: BoxDecoration(color: style.color, shape: BoxShape.circle),
            ),
          Text(part, style: style),
        ],
      ],
    );
  }
}

/// 兩三個選項的切換（`.details-switch`）：選中的浮起來；[small] 是組成那一個（`.is-small`）。
class _Switch<T> extends StatelessWidget {
  const _Switch({
    required this.label,
    required this.items,
    required this.value,
    required this.onChanged,
    this.small = false,
  });

  final String label;
  final List<(T, String)> items;
  final T value;
  final ValueChanged<T> onChanged;
  final bool small;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final height = small ? 18 * 13 / 14 : (touch ? 28 * 13 / 14 : 20 * 13 / 14);
    final pad = small ? 7.0 : (touch ? 12.0 : 8.0);
    final size = small ? 10.6786 : 11.1429;
    return Semantics(
      label: label,
      explicitChildNodes: true,
      child: Container(
        padding: EdgeInsets.all(2 * k),
        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (index, (id, name)) in items.indexed) ...[
              if (index > 0) SizedBox(width: 2 * k),
              FocusTap(
                onTap: () => onChanged(id),
                radius: TapSizes.radiusXs * 6 / 5 * k,
                unit: k,
                child: Semantics(
                  container: true,
                  button: true,
                  toggled: id == value,
                  label: name,
                  onTap: () => onChanged(id),
                  excludeSemantics: true,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onChanged(id),
                    child: Container(
                      height: height,
                      padding: EdgeInsets.symmetric(horizontal: pad * k),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: id == value ? (theme.dark ? c.borderStrong : c.panelBg) : null,
                        borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                        boxShadow: id == value && !theme.dark
                            ? [
                                BoxShadow(color: const Color(0x14141413), offset: Offset(0, 1 * k), blurRadius: 2 * k),
                                BoxShadow(color: c.border, spreadRadius: 1 * k),
                              ]
                            : null,
                      ),
                      child: Text(
                        name,
                        style: TapText.sans(
                          size,
                          height: size * 1.5,
                          weight: FontWeight.w500,
                          color: id == value ? c.fg : c.mutedFg,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 一條細長條（`.details-tool-bar i`）：6 高、膠囊形，最少 3 寬。
class _Bar extends StatelessWidget {
  const _Bar({required this.share, required this.color});

  final double share;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return LayoutBuilder(
      builder: (context, box) => Align(
        alignment: Alignment.centerLeft,
        child: Container(
          width: math.max(3 * k, box.maxWidth * share.clamp(0, 1)),
          height: 6 * k,
          decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
        ),
      ),
    );
  }
}

/// 「用量与上下文」那一段的內容（Bento 圓角卡片儀表板排法）。
class UsageBlocks extends StatelessWidget {
  const UsageBlocks({
    super.key,
    required this.usage,
    required this.turns,
    required this.summary,
    required this.more,
    required this.meters,
    this.contextDetail,
    this.cpaStore,
    required this.models,
    required this.tools,
    required this.edits,
    required this.onJump,
    this.onChanges,
  });

  final SessionUsageReport? usage;
  final List<TurnPoint> turns;
  final TurnSummary summary;

  /// 還有更早的紀錄沒讀進來：輪數與累計寫「+」，讀出列不寫第幾輪。
  final bool more;
  final List<Meter> meters;

  /// 上下文細項（快取讀取／寫入／新輸入），供上下文 Bento 卡片畫出多色分段條與 2×2 圖例。
  final ContextDetail? contextDetail;

  /// 可選的 CPA 帳號池額度狀態（僅在啟用 cpa-quota 插件且配置啟用時呈現）。
  final CpaQuotaStore? cpaStore;
  final List<ModelShare> models;
  final List<ToolStat> tools;
  final ({int files, int added, int removed}) edits;
  final ValueChanged<String> onJump;

  /// 點擊「活动」右上角的改動統計（檔案數與增刪行）直達「改动」分頁。
  final VoidCallback? onChanges;

  /// 這一段要不要出現（有任何一塊）。
  static bool shown({
    required SessionUsageReport? usage,
    required List<TurnPoint> turns,
    required List<Meter> meters,
    required List<ModelShare> models,
    required List<ToolStat> tools,
    required int files,
    bool hasCpa = false,
  }) =>
      (usage != null && totalTokens(usage.total) > 0) ||
      models.isNotEmpty ||
      meters.isNotEmpty ||
      hasCpa ||
      chartable(turns) ||
      tools.isNotEmpty ||
      files > 0;

  /// 至少兩輪、而且有用時或花費才畫長條圖。
  static bool chartable(List<TurnPoint> turns) =>
      turns.length >= 2 && turns.any((turn) => turn.ms != null || (turn.cost ?? 0) != 0);

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final usage = this.usage;
    final cpa = cpaStore;
    final blocks = <Widget>[
      if (usage != null && totalTokens(usage.total) > 0)
        _UsageBlock(usage: usage, turns: turns, summary: summary, more: more),
      if (meters.isNotEmpty) _Meters(meters, contextDetail: contextDetail),
      if (cpa != null && (cpa.snapshot?.active ?? false)) CpaPoolCard(store: cpa),
      if (usage != null && models.isNotEmpty) _Models(models),
      if (chartable(turns)) TurnChart(turns: turns, complete: !more, onJump: onJump),
      if (tools.isNotEmpty || edits.files > 0) _Activities(tools: tools, edits: edits, onChanges: onChanges),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, block) in blocks.indexed) ...[if (index > 0) SizedBox(height: 12 * k), block],
      ],
    );
  }
}

/// 用量：頂部雙欄 Bento KPI 卡（估算花費／總 token 搭配趨勢面積 Sparkline）＋精簡元資訊膠囊＋組成細隙分段卡。
class _UsageBlock extends StatelessWidget {
  const _UsageBlock({required this.usage, required this.turns, required this.summary, required this.more});

  final SessionUsageReport usage;
  final List<TurnPoint> turns;
  final TurnSummary summary;
  final bool more;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final total = usage.total;
    final tokens = totalTokens(total);
    final hit = cacheHitRate(total);
    final cost = total.costUsd;
    final replies = usage.byModel.fold(0, (sum, model) => sum + model.messages);
    final meta = [
      if (summary.count > 0) '${summary.count}${more ? '+' : ''} 轮',
      if (summary.spentMs > 0) '累计 ${duration(summary.spentMs)}${more ? '+' : ''}',
      if (summary.timed > 0) '平均每轮 ${duration(summary.totalMs / summary.timed)}',
      if (replies > 0) '${formatCount(replies)} 次回复',
    ];
    final hero = cost != null ? '${formatUsd(cost)}${usage.costPartial ? '+' : ''}' : formatTokens(tokens);
    final turnCosts = [
      for (final t in turns)
        if ((t.cost ?? 0) > 0) t.cost!,
    ];
    final turnTimes = [
      for (final t in turns)
        if ((t.ms ?? 0) > 0) t.ms!.toDouble(),
    ];

    final leftCard = cost != null
        ? KpiSparkCard(
            icon: TapIcon.receipt,
            label: '估算花费',
            value: hero,
            note: '${formatTokens(tokens)} tokens',
            series: turnCosts.isNotEmpty ? turnCosts : [cost],
            accent: c.brand,
            sparkHeight: 22,
            compact: true,
            semanticsLabel: '估算花费 $hero，按 API 标价估算，含子代理；订阅额度不按此计费。${usage.costPartial ? '部分模型不在价格表里，花费偏低。' : ''}',
          )
        : KpiSparkCard(
            icon: TapIcon.layers,
            label: '用量',
            value: formatTokens(tokens),
            unit: 'tokens',
            note: replies > 0 ? '${formatCount(replies)} 次回复' : null,
            series: turnTimes.isNotEmpty ? turnTimes : [tokens.toDouble()],
            accent: c.brand,
            sparkHeight: 22,
            compact: true,
            semanticsLabel: '${formatCount(tokens)} tokens',
          );

    final rightCard = cost != null
        ? KpiSparkCard(
            icon: TapIcon.layers,
            label: '总 token',
            value: formatTokens(tokens),
            note: hit != null ? '缓存命中 ${formatHitRate(hit)}' : (replies > 0 ? '${formatCount(replies)} 次回复' : null),
            series: turnTimes.isNotEmpty ? turnTimes : [tokens.toDouble()],
            accent: c.success,
            sparkHeight: 22,
            compact: true,
          )
        : (hit != null
              ? KpiSparkCard(
                  icon: TapIcon.zap,
                  label: '缓存命中',
                  value: formatHitRate(hit),
                  note: summary.spentMs > 0 ? '累计 ${duration(summary.spentMs)}' : null,
                  series: [(hit * 100).clamp(0.0, 100.0)],
                  maxValue: 100,
                  accent: c.success,
                  sparkHeight: 22,
                  compact: true,
                )
              : null);

    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          if (rightCard != null)
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  Expanded(child: leftCard),
                  Expanded(child: rightCard),
                ],
              ),
            )
          else
            leftCard,
          if (meta.isNotEmpty)
            Wrap(
              spacing: 5 * k,
              runSpacing: 4 * k,
              children: [for (final part in meta) MetricPill(text: part, compact: true)],
            ),
          _Composition(tokens: total, costs: costParts(usage.byModel.map((model) => model.costs))),
        ],
      ),
    );
  }
}

/// 組成（Bento 卡片）：多色細隙堆疊條 ＋ 2×2 緊湊圖例；點或懸停一項標出那一段，查得到價格時可切換花費或 Token。
class _Composition extends StatefulWidget {
  const _Composition({required this.tokens, required this.costs});

  final UsageTokens tokens;
  final List<Part> costs;

  @override
  State<_Composition> createState() => _CompositionState();
}

class _CompositionState extends State<_Composition> {
  var _byCost = true;
  String? _active;
  String? _hover;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final byCost = _byCost && widget.costs.isNotEmpty;
    final parts = byCost ? widget.costs : compositionParts(widget.tokens);
    final lit = _hover ?? _active;
    void pick(String key) => setState(() => _active = _active == key ? null : key);
    return BentoCard(
      padding: EdgeInsets.fromLTRB(11 * k, 10 * k, 11 * k, 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 9 * k,
        children: [
          Row(
            children: [
              const _Label('构成', icon: TapIcon.chartColumn),
              const Spacer(),
              if (widget.costs.isNotEmpty)
                _Switch<bool>(
                  label: '组成按什么算',
                  small: true,
                  items: const [(true, '花费'), (false, 'Token')],
                  value: byCost,
                  onChanged: (value) => setState(() => _byCost = value),
                ),
            ],
          ),
          SegmentedBar(
            height: 7.5,
            activeKey: lit,
            onTapSegment: pick,
            semanticsLabel: parts.map((part) => '${partLabels[part.key]} ${formatShare(part.share)}').join('，'),
            segments: [
              for (final part in parts)
                BarSegment(key: part.key, value: part.value, color: _partColor(context, part.key)),
            ],
          ),
          LegendGrid(
            compact: true,
            activeKey: _active,
            litKey: lit,
            onTap: pick,
            onHover: (key, on) => setState(() => _hover = on ? key : null),
            items: [
              for (final part in parts)
                LegendItem(
                  key: part.key,
                  label: partLabels[part.key]!,
                  value: byCost ? formatUsd(part.value) : formatTokens(part.value),
                  share: formatShare(part.share),
                  color: _partColor(context, part.key),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 上下文與額度（Bento 卡片化）：上下文卡片含大號百分比＋多色分段細隙條＋2×2 圖例；同種類型的額度時間窗（例如 5 小時與本週）
/// 合併收進同一張 Bento 卡片，以精細分隔線銜接。
class _Meters extends StatelessWidget {
  const _Meters(this.meters, {this.contextDetail});

  final List<Meter> meters;
  final ContextDetail? contextDetail;

  static String _kindOf(Meter meter) => meter.key.startsWith('limit:') ? meter.key.substring(6) : meter.key;

  static int? _windowMinutesOf(Meter meter) => switch (meter.label) {
    '5 小时' => 300,
    '本周' => 10080,
    '本月' => 43200,
    _ => null,
  };

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final p = metricPalette(context);
    final contextMeters = [
      for (final meter in meters)
        if (meter.key == 'context') meter,
    ];
    final limitMeters = [
      for (final meter in meters)
        if (meter.key != 'context') meter,
    ];
    final limitGroups = groupByLimitKind(limitMeters, kindOf: _kindOf, windowMinutesOf: _windowMinutesOf);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        for (final meter in contextMeters)
          Semantics(
            container: true,
            label: meter.title ?? '${meter.label} ${meter.percent}%',
            excludeSemantics: true,
            child: _contextCard(context, meter, c, k, p),
          ),
        for (final group in limitGroups) _limitGroupCard(context, group, c, k),
      ],
    );
  }

  Widget _contextCard(
    BuildContext context,
    Meter meter,
    TapColors c,
    double k,
    ({Color cacheRead, Color cacheWrite, Color input, Color output, Color track, Color warnText}) p,
  ) {
    final detail = contextDetail;
    final parts = detail?.parts;
    final high = meter.percent >= 80;
    final window = detail?.window ?? 100;
    final tokens = detail?.tokens ?? meter.percent;
    final free = detail != null ? math.max(0, detail.window - detail.tokens) : 0;
    final segments = parts != null && !high && detail != null
        ? [
            BarSegment(key: 'cacheRead', value: parts.cacheRead.toDouble(), color: p.cacheRead),
            BarSegment(key: 'cacheWrite', value: parts.cacheWrite.toDouble(), color: p.cacheWrite),
            BarSegment(key: 'input', value: parts.input.toDouble(), color: p.input),
          ]
        : [
            BarSegment(
              key: 'used',
              value: detail != null ? tokens.toDouble() : meter.percent.toDouble(),
              color: high ? c.warning : p.cacheRead,
            ),
          ];
    return BentoCard(
      padding: EdgeInsets.fromLTRB(11 * k, 10 * k, 11 * k, 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              const _Label('上下文', icon: TapIcon.layers),
              const Spacer(),
              if (meter.note != null)
                Text(
                  meter.note!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(
                    11.1429,
                    height: 15.5,
                    weight: FontWeight.w500,
                    color: c.fg2,
                  ).copyWith(fontFeatures: metricTabular),
                ),
            ],
          ),
          PercentBarRow(
            percent: meter.percent,
            warn: high,
            size: 21,
            bar: SegmentedBar(segments: segments, total: detail != null ? window.toDouble() : 100, height: 7.5),
          ),
          if (parts != null && detail != null)
            LegendGrid(
              compact: true,
              items: [
                LegendItem(key: 'cacheRead', label: '缓存读取', value: formatTokens(parts.cacheRead), color: p.cacheRead),
                LegendItem(
                  key: 'cacheWrite',
                  label: '缓存写入',
                  value: formatTokens(parts.cacheWrite),
                  color: p.cacheWrite,
                ),
                LegendItem(key: 'input', label: '新输入', value: formatTokens(parts.input), color: p.input),
                LegendItem(key: 'free', label: '剩余', value: formatTokens(free), color: c.borderStrong),
              ],
            ),
        ],
      ),
    );
  }

  Widget _limitGroupCard(BuildContext context, LimitGroup<Meter> group, TapColors c, double k) {
    final grouped = group.title != null;
    final alignBar = group.items.length > 1;
    return BentoCard(
      padding: EdgeInsets.fromLTRB(11 * k, 9 * k, 11 * k, 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (group.title != null) ...[
            Row(
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.gauge, size: 12.5 * k, color: c.mutedFg),
                Expanded(
                  child: Text(
                    group.title!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.6071, height: 16.5, weight: FontWeight.w600, color: c.fg),
                  ),
                ),
              ],
            ),
            SizedBox(height: 8 * k),
          ],
          for (final (index, meter) in group.items.indexed) ...[
            if (index > 0)
              Padding(
                padding: EdgeInsets.symmetric(vertical: 8 * k),
                child: Container(height: k, color: c.border),
              ),
            _limitRow(context, meter, c, k, showIcon: !grouped, alignBar: alignBar, grouped: grouped),
          ],
        ],
      ),
    );
  }

  Widget _limitRow(
    BuildContext context,
    Meter meter,
    TapColors c,
    double k, {
    required bool showIcon,
    required bool alignBar,
    required bool grouped,
  }) {
    final high = meter.percent >= 80;
    final label = grouped ? (limitGroupInfo(_kindOf(meter)).subLabel ?? meter.label) : meter.label;
    return Semantics(
      container: true,
      label: meter.title ?? '${meter.label} ${meter.percent}%',
      excludeSemantics: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              _Label(label, icon: showIcon ? TapIcon.gauge : null),
              const Spacer(),
              if (meter.note != null)
                MetricPill(text: meter.note!, tone: high ? MetricTone.warning : MetricTone.neutral, compact: true),
            ],
          ),
          PercentBarRow(
            percent: meter.percent,
            warn: high,
            size: 19,
            minLabelWidth: alignBar ? 44 : null,
            bar: SegmentedBar(
              segments: [
                BarSegment(key: meter.key, value: meter.percent.toDouble(), color: high ? c.warning : c.brand),
              ],
              total: 100,
              height: 6.5,
            ),
          ),
        ],
      ),
    );
  }
}

/// 依模型（Bento 卡片）：每個模型一列（名稱、佔比的細條、花費），下一行是佔比、回覆次數與 token；由多到少。
class _Models extends StatelessWidget {
  const _Models(this.rows);

  final List<ModelShare> rows;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final p = _palette(context);
    final most = rows.fold(0.0001, (most, row) => math.max(most, row.share));
    return BentoCard(
      padding: EdgeInsets.fromLTRB(11 * k, 10 * k, 11 * k, 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SectionHead(
            title: '按模型',
            icon: TapIcon.sparkles,
            trailing: MetricPill(text: '${rows.length} 个模型', compact: true),
          ),
          for (final (index, row) in rows.indexed) ...[
            if (index > 0) SizedBox(height: 10 * k),
            Semantics(
              container: true,
              label:
                  '${turnModelName(row.model)} ${row.cost != null ? formatUsd(row.cost!) : formatTokens(row.tokens)}，'
                  '${formatShare(row.share)} · ${formatCount(row.messages)} 次回复 · ${formatTokens(row.tokens)} tokens',
              excludeSemantics: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      SizedBox(
                        width: 96 * 13 / 14,
                        child: Text(
                          turnModelName(row.model),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg),
                        ),
                      ),
                      SizedBox(width: 10 * k),
                      Expanded(
                        child: _Bar(share: row.share / most, color: index == 0 ? c.brandFill : p.bar),
                      ),
                      SizedBox(width: 10 * k),
                      Text(
                        row.cost != null ? formatUsd(row.cost!) : formatTokens(row.tokens),
                        style: TapText.sans(
                          12.0714,
                          height: 18.1071,
                          weight: FontWeight.w600,
                          color: c.fg,
                        ).copyWith(fontFeatures: metricTabular),
                      ),
                    ],
                  ),
                  SizedBox(height: 3 * k),
                  Text(
                    '${formatShare(row.share)} · ${formatCount(row.messages)} 次回复 · ${formatTokens(row.tokens)} tokens',
                    style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 模型的名稱：照收尾列的寫法（「Opus 5.5」）；讀不懂的照原樣，沒有的寫「未知模型」。
String turnModelName(String model) => turnModel(model) ?? (model.isEmpty ? '未知模型' : model);

/// 活動（Bento 卡片）：這段對話各種工具用了幾次（細長條，由多到少），右上角是改了幾個檔案與增刪行數（可點擊直達「改动」）。
class _Activities extends StatelessWidget {
  const _Activities({required this.tools, required this.edits, this.onChanges});

  final List<ToolStat> tools;
  final ({int files, int added, int removed}) edits;
  final VoidCallback? onChanges;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final p = _palette(context);
    final most = tools.fold(1, (most, tool) => math.max(most, tool.count));
    final small = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    Widget? editStats;
    if (edits.files > 0) {
      final content = Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5 * k,
        children: [
          MetricPill(text: '${edits.files} 个文件', compact: true),
          if (edits.added > 0)
            Text(
              '+${formatCount(edits.added)}',
              style: small.copyWith(color: c.success, fontWeight: tapWeight(FontWeight.w600)),
            ),
          if (edits.removed > 0)
            Text(
              '−${formatCount(edits.removed)}',
              style: small.copyWith(color: c.destructive, fontWeight: tapWeight(FontWeight.w600)),
            ),
          if (onChanges != null) TapIconView(TapIcon.chevronRight, size: 12 * k, color: c.mutedFg),
        ],
      );
      editStats = onChanges == null
          ? content
          : TouchHitPad(
              minHeight: 36,
              child: FocusTap(
                onTap: onChanges,
                radius: TapSizes.radiusSm * k,
                unit: k,
                child: Semantics(
                  container: true,
                  button: true,
                  label: '查看 ${edits.files} 个文件的改动',
                  onTap: onChanges,
                  excludeSemantics: true,
                  child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onChanges, child: content),
                ),
              ),
            );
    }
    return BentoCard(
      padding: EdgeInsets.fromLTRB(11 * k, 10 * k, 11 * k, 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SectionHead(title: '活动', icon: TapIcon.activity, trailing: editStats),
          for (final (index, tool) in tools.indexed) ...[
            if (index > 0) SizedBox(height: 2 * k),
            Semantics(
              container: true,
              label: '${tool.label} ${tool.count}',
              excludeSemantics: true,
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: 24 * 13 / 14),
                child: Row(
                  children: [
                    SizedBox(
                      width: 52 * 13 / 14,
                      child: Text(
                        tool.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
                      ),
                    ),
                    SizedBox(width: 10 * k),
                    Expanded(
                      child: _Bar(share: tool.count / most, color: index == 0 ? c.brandFill : p.bar),
                    ),
                    SizedBox(width: 10 * k),
                    SizedBox(
                      width: 32 * 13 / 14,
                      child: Text(
                        formatCount(tool.count),
                        textAlign: TextAlign.right,
                        style: TapText.sans(
                          11.6071,
                          height: 17.4107,
                          weight: FontWeight.w500,
                          color: c.fg,
                        ).copyWith(fontFeatures: metricTabular),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ── 每一輪的長條圖 ──

/// 長條圖的版面：上緣留給刻度字，下面是時刻的刻度帶。
const _top = 6.0;
const _plot = 84.0;
const _axis = 18.0;

/// 每一輪的花費或用時（最近 30 輪）：點或拖過在上面的讀出列看那一輪的數字、時刻與提問；滑鼠點長條（或讀出列的「定位」）
/// 跳到對話裡的那一輪。
class TurnChart extends StatefulWidget {
  const TurnChart({super.key, required this.turns, required this.complete, required this.onJump});

  final List<TurnPoint> turns;

  /// 紀錄全部載入了：讀出列才寫第幾輪。
  final bool complete;
  final ValueChanged<String> onJump;

  @override
  State<TurnChart> createState() => _TurnChartState();
}

class _TurnChartState extends State<TurnChart> {
  /// 選了看花費（true）或用時（false）；沒選過是 null。
  bool? _choice;

  /// 使用者明確點選／拖選／鍵盤選中的那一輪；不會被滑鼠掠過改寫。
  String? _picked;

  /// 桌面滑鼠懸停暫時預覽的輪次；移出圖表後自動清零並恢復 [_picked]。
  String? _hovered;
  var _mouse = false;

  /// 圖表的鍵盤焦點（網頁端 `div.details-plot` 是 tabindex="0" 的 slider）：滑鼠點了不拿（跟按鈕一樣），按到別處失焦。
  final _focus = TapFocusNode(debugLabel: '每一轮的图表');

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final p = _palette(context);
    final touch = UiScale.touchOf(context);
    final turns = widget.turns;
    final shown = turns.length > chartTurns ? turns.sublist(turns.length - chartTurns) : turns;
    final offset = turns.length - shown.length;
    final priced = shown.where((turn) => (turn.cost ?? 0) > 0).length;
    final timed = shown.where((turn) => turn.ms != null).length;
    // 至少兩輪帶得出花費才畫花費；預設看花費，只有少數幾輪帶得出花費時改看用時。
    final hasCost = priced >= 2;
    final hasTime = timed > 0;
    final cost = _choice == false && hasTime
        ? false
        : _choice == true && hasCost
        ? true
        : hasCost && priced * 2 >= timed;
    double? valueOf(TurnPoint turn) => cost ? turn.cost : turn.ms?.toDouble();
    final max = shown.fold(0.0, (most, turn) => math.max(most, valueOf(turn) ?? 0));
    final ceiling = cost ? niceCeiling(max) : durationCeiling(max).toDouble();
    String tick(double value) => cost ? costTick(value) : durationTick(value);
    final activeKey = _hovered ?? _picked;
    final found = activeKey == null ? -1 : shown.indexWhere((turn) => turn.key == activeKey);
    final current = found >= 0 ? found : shown.length - 1;
    final point = shown[current];
    final now = clock.now().millisecondsSinceEpoch;
    String costText(TurnPoint turn) => turn.cost != null ? formatUsd(turn.cost!) : '';
    String timeText(TurnPoint turn) => turn.ms != null ? duration(turn.ms!) : '';
    // 還在做的那一輪沒有花費、用時也還會變：只寫「进行中」。
    final primary = point.live
        ? '进行中'
        : ((cost ? costText(point) : timeText(point)).isEmpty ? '—' : (cost ? costText(point) : timeText(point)));
    final secondary = point.live ? '' : (cost ? timeText(point) : costText(point));
    final place = [if (widget.complete) '第 ${offset + current + 1} 轮', if (point.at != null) turnClock(point.at!, now)];
    final title = cost ? '每轮花费' : '每轮用时';
    final muted = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    return BentoCard(
      padding: EdgeInsets.fromLTRB(11 * k, 10 * k, 11 * k, 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SectionHead(
            title: title,
            icon: TapIcon.chartColumn,
            trailing: hasCost && hasTime
                ? _Switch<bool>(
                    label: '长条显示',
                    items: const [(true, '花费'), (false, '用时')],
                    value: cost,
                    onChanged: (value) => setState(() => _choice = value),
                  )
                : null,
          ),
          // 讀出列：數值在前、第幾輪與時刻退後，提問獨佔一行；「定位」跨前兩行置中。高度固定，不跳。
          Semantics(
            liveRegion: true,
            container: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.baseline,
                            textBaseline: TextBaseline.alphabetic,
                            children: [
                              Text(
                                primary,
                                style: TapText.sans(
                                  13.9286,
                                  height: 18.75,
                                  weight: FontWeight.w600,
                                  color: c.fg,
                                ).copyWith(letterSpacing: -0.14, fontFeatures: const [FontFeature.tabularFigures()]),
                              ),
                              if (secondary.isNotEmpty) ...[
                                SizedBox(width: 8 * k),
                                Text(secondary, style: TapText.sans(11.6071, height: 17.4107, color: c.fg2)),
                              ],
                            ],
                          ),
                          SizedBox(height: 4 * k),
                          SizedBox(
                            height: 16 * 13 / 14,
                            child: _Dots(place, style: muted),
                          ),
                        ],
                      ),
                    ),
                    SizedBox(width: 10 * k),
                    _JumpButton(onTap: () => widget.onJump(point.key)),
                  ],
                ),
                SizedBox(height: 4 * k),
                Text(
                  point.prompt ?? ' ',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
                ),
              ],
            ),
          ),
          SizedBox(height: 10 * k),
          LayoutBuilder(
            builder: (context, box) {
              final width = box.maxWidth;
              // 右邊留刻度字的寬度（10px 的數字大約 6px 寬）。
              final gutter = (tick(ceiling).length * 6 + 8) * k;
              final plotWidth = math.max(0.0, width - gutter);
              final layout = barLayout(
                [for (final turn in shown) valueOf(turn)],
                plotWidth,
                _plot * k,
                ceiling,
                maxWidth: 10 * k,
                gap: 2 * k,
              );
              int indexAt(Offset at) =>
                  layout.slot <= 0 ? current : (at.dx / layout.slot).floor().clamp(0, shown.length - 1);
              void choose(Offset at) => setState(() {
                _picked = shown[indexAt(at)].key;
                _hovered = null;
              });
              return Semantics(
                slider: true,
                label: title,
                value: [...place, primary, secondary].where((part) => part.isNotEmpty).join('，'),
                increasedValue: current + 1 < shown.length ? '第 ${offset + current + 2} 轮' : null,
                decreasedValue: current > 0 ? '第 ${offset + current} 轮' : null,
                onIncrease: current + 1 < shown.length ? () => setState(() => _picked = shown[current + 1].key) : null,
                onDecrease: current > 0 ? () => setState(() => _picked = shown[current - 1].key) : null,
                // 鍵盤：方向鍵、Home、End 換一輪，Enter、空白鍵在對話裡定位這一輪；用鍵盤移到時外框離 4、圓角 6。
                child: Focus(
                  focusNode: _focus,
                  includeSemantics: false,
                  onKeyEvent: (node, event) {
                    if (event is KeyUpEvent) return KeyEventResult.ignored;
                    final key = event.logicalKey;
                    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.space) {
                      widget.onJump(shown[current].key);
                      return KeyEventResult.handled;
                    }
                    final next = key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowDown
                        ? current - 1
                        : key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.arrowUp
                        ? current + 1
                        : key == LogicalKeyboardKey.home
                        ? 0
                        : key == LogicalKeyboardKey.end
                        ? shown.length - 1
                        : null;
                    if (next == null) return KeyEventResult.ignored;
                    setState(() => _picked = shown[next.clamp(0, shown.length - 1)].key);
                    return KeyEventResult.handled;
                  },
                  child: ListenableBuilder(
                    listenable: Listenable.merge([_focus, KeyModality.instance.keyboard]),
                    builder: (context, child) => FocusRing(
                      on: _focus.hasPrimaryFocus && KeyModality.instance.keyboard.value,
                      radius: TapSizes.radiusSm * 3 / 4 * k,
                      offset: 4,
                      unit: k,
                      child: child!,
                    ),
                    // 手機上左右拖著看每一輪：這一劃不拖動外層的右側欄（ui/swipe_yield.dart）。
                    child: SwipeYield(
                      yields: () => true,
                      child: Listener(
                        onPointerDown: (event) => _mouse = event.kind == PointerDeviceKind.mouse,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapDown: (details) => choose(details.localPosition),
                          // 滑鼠點長條直接跳過去；觸控的一點只是看數字（再點讀出列的「定位」）。
                          onTapUp: (details) {
                            if (_mouse) widget.onJump(shown[indexAt(details.localPosition)].key);
                          },
                          onHorizontalDragStart: (details) => choose(details.localPosition),
                          onHorizontalDragUpdate: (details) => choose(details.localPosition),
                          child: MouseRegion(
                            onHover: touch
                                ? null
                                : (event) {
                                    final key = shown[indexAt(event.localPosition)].key;
                                    if (_hovered != key) setState(() => _hovered = key);
                                  },
                            onExit: touch
                                ? null
                                : (_) {
                                    if (_hovered != null) setState(() => _hovered = null);
                                  },
                            child: CustomPaint(
                              size: Size(width, (_top + _plot + _axis) * k),
                              painter: _ChartPainter(
                                layout: layout,
                                shown: shown,
                                current: current,
                                plotWidth: plotWidth,
                                width: width,
                                ceilingText: tick(ceiling),
                                first: shown.first.at == null ? null : turnClock(shown.first.at!, now),
                                last: shown.length > 1 && shown.last.at != null ? turnClock(shown.last.at!, now) : null,
                                k: k,
                                colors: (
                                  grid: c.border.withValues(alpha: c.border.a * 0.8),
                                  baseline: c.borderStrong,
                                  tick: c.mutedFg,
                                  pick: p.pick,
                                  bar: p.bar,
                                  live: p.live,
                                  picked: c.brand,
                                  livePicked: mix(c.brand, 0.6, c.surface, space: MixSpace.oklab),
                                ),
                                tickStyle: TapText.sans(
                                  9.2857,
                                  height: 9.2857 * 1.2,
                                  color: c.mutedFg,
                                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

/// 讀出列的「定位」（`.details-jump`）：觸控時 --hit 高、淡灰底。
class _JumpButton extends StatefulWidget {
  const _JumpButton({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_JumpButton> createState() => _JumpButtonState();
}

class _JumpButtonState extends State<_JumpButton> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final lit = !touch && _over;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * 7 / 8 * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: '定位',
        hint: '在对话里定位这一轮',
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              height: touch ? hitOf(context) : 28 * 13 / 14,
              padding: EdgeInsets.symmetric(horizontal: (touch ? 10 : 8) * k),
              decoration: BoxDecoration(
                color: touch || lit ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TapIconView(TapIcon.locateFixed, size: 14 * k, color: lit ? c.fg : c.fg2),
                  SizedBox(width: 5 * k),
                  Text(
                    '定位',
                    style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: lit ? c.fg : c.fg2),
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

class _ChartPainter extends CustomPainter {
  _ChartPainter({
    required this.layout,
    required this.shown,
    required this.current,
    required this.plotWidth,
    required this.width,
    required this.ceilingText,
    required this.first,
    required this.last,
    required this.k,
    required this.colors,
    required this.tickStyle,
  });

  final ({double slot, List<Bar> bars}) layout;
  final List<TurnPoint> shown;
  final int current;
  final double plotWidth;
  final double width;
  final String ceilingText;
  final String? first;
  final String? last;
  final double k;
  final ({Color grid, Color baseline, Color tick, Color pick, Color bar, Color live, Color picked, Color livePicked})
  colors;
  final TextStyle tickStyle;

  void _text(Canvas canvas, String text, Offset at, {bool end = false, bool middle = false}) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: tickStyle),
      textDirection: TextDirection.ltr,
    )..layout();
    final x = end ? at.dx - painter.width : at.dx;
    // middle：照網頁端的 dominant-baseline: central 置中；不然 at 是基線。
    final y = middle
        ? at.dy - painter.height / 2
        : at.dy - painter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    painter.paint(canvas, Offset(x, y));
    painter.dispose();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final top = _top * k;
    final plot = _plot * k;
    // 刻度線在半個像素上（網頁端照整數再加 0.5），畫出來是 1 寬的實線。
    double y(double share) => (top + plot - share * plot).roundToDouble() + 0.5;
    final line = Paint()
      ..strokeWidth = 1
      ..color = colors.grid;
    canvas.drawLine(Offset(0, y(1)), Offset(plotWidth, y(1)), line);
    canvas.drawLine(Offset(0, y(0.5)), Offset(plotWidth, y(0.5)), line);
    _text(canvas, ceilingText, Offset(width, y(1)), end: true, middle: true);
    final slot = layout.slot;
    if (slot > 0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(current * slot, top, slot, plot), Radius.circular(math.min(3, slot / 2))),
        Paint()..color = colors.pick,
      );
    }
    for (final bar in layout.bars) {
      final turn = shown[bar.index];
      final picked = bar.index == current;
      final color = turn.live
          ? (picked ? colors.livePicked : colors.live)
          : picked
          ? colors.picked
          : colors.bar;
      // 上面兩角圓、貼著基線的一端是直角（barPath，半徑 2）。
      final r = math.max(0.0, math.min(2 * k, math.min(bar.width / 2, bar.height)));
      canvas.drawRRect(
        RRect.fromRectAndCorners(
          Rect.fromLTWH(bar.x, bar.y + top, bar.width, bar.height),
          topLeft: Radius.circular(r),
          topRight: Radius.circular(r),
        ),
        Paint()..color = color,
      );
    }
    canvas.drawLine(
      Offset(0, top + plot + 0.5),
      Offset(plotWidth, top + plot + 0.5),
      Paint()
        ..strokeWidth = 1
        ..color = colors.baseline,
    );
    if (first != null) _text(canvas, first!, Offset(0, top + plot + 13 * k));
    if (last != null) _text(canvas, last!, Offset(plotWidth, top + plot + 13 * k), end: true);
  }

  @override
  bool shouldRepaint(_ChartPainter old) =>
      old.layout != layout ||
      old.current != current ||
      old.width != width ||
      old.colors != colors ||
      old.ceilingText != ceilingText ||
      old.first != first ||
      old.last != last;
}
