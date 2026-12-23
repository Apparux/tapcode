// 收尾列點用時與花費打開的小框：這一輪的用量。對應 web/src/TurnStats.tsx 與 turnStats.css：上面是估算花費（沒有價格時是
// token 總數）與完成時刻，一行小字寫用時、回覆次數、輸出速度與快取命中；下面一類一列：输入、缓存读取、缓存写入、输出的
// token 數與估算的花費（顏色跟「详情」的 token 組成一樣），最後一句說明怎麼算的。小框的左緣對齊按鈕（不超出畫面），上方
// 放得下就放上方，否則下方；點外面、按 Esc、自己捲動對話、按鈕捲出畫面、視窗大小變了就收起，程式調整捲動位置時跟著按鈕
// （跟「复制为图片」的小框一樣，畫在最上層；ui/anchor_follow.dart）。
// 數字照網頁端量的（measure.mjs 的 turn 情境 STEP=stats，手機 402×874、電腦 1280×860）：跟著介面大小的照觸控的數寫，
// 固定的 CSS 像素在滑鼠操作時乘 desktopPx。
//
// 跟網頁端的差別：上下的邊界讓開系統的安全區域（狀態列、Home 指示條），跟「复制为图片」的小框一樣。
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../logic/format.dart' as format show clock;
import '../../logic/transcript.dart' show TurnItem, TurnTokens, duration;
import '../../logic/usage.dart';
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/anchor_follow.dart';
import '../../ui/float_portal.dart';
import '../../ui/metric_cards.dart';
import '../../ui/theme_surface.dart';
import '../../ui/ui_scale.dart';

/// 介面縮放（觸控 13/14）下的長度：網頁端的 `calc(N * var(--u))`。
double _u(double value) => value * 13 / 14;

/// 一類一列（網頁端的 ROWS）：鍵與名稱。
const _rows = [('input', '输入'), ('cacheRead', '缓存读取'), ('cacheWrite', '缓存写入'), ('output', '输出')];

int _tokensOf(TurnTokens tokens, String key) => switch (key) {
  'input' => tokens.input,
  'cacheRead' => tokens.cacheRead,
  'cacheWrite' => tokens.cacheWrite,
  _ => tokens.output,
};

/// 各類的顏色（與「详情」的 token 組成共用同一組主題衍生色盤）。
Color _swatch(BuildContext context, String key) => metricPartColor(context, key);

/// 掛在收尾列的用量按鈕（[child]）上：[open] 時冒出小框，對齊按鈕（放得下時在上方，不然在下方）。
class TurnStatsMenu extends StatefulWidget {
  const TurnStatsMenu({super.key, required this.open, required this.item, required this.onClose, required this.child});

  final bool open;

  /// 這一輪的收尾列（完成時刻、用時、花費、速度與 token）。
  final TurnItem item;
  final VoidCallback onClose;
  final Widget child;

  @override
  State<TurnStatsMenu> createState() => _TurnStatsMenuState();
}

class _TurnStatsMenuState extends State<TurnStatsMenu> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();
  // 冒出來（rise-in：TapMotion.fast，從下面 6 淡入）。
  late final _enter = AnimationController(vsync: this, duration: TapMotion.fast);
  final _group = Object();
  Size? _screen;
  late final _follow = AnchorFollow(onClose: () => widget.onClose());

  @override
  void initState() {
    super.initState();
    if (widget.open) WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didUpdateWidget(TurnStatsMenu old) {
    super.didUpdateWidget(old);
    if (old.open != widget.open) WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  void _sync() {
    if (!mounted) return;
    if (widget.open && !_portal.isShowing) {
      _portal.show();
      _enter.forward(from: 0);
      _listen(true);
    } else if (!widget.open && _portal.isShowing) {
      _portal.hide();
      _listen(false);
    }
  }

  /// 自己捲動對話、按鈕捲出畫面、按 Esc 就收起；程式調整捲動位置時跟著按鈕（網頁端 anchorFollow.ts，見 ui/anchor_follow.dart）。
  void _listen(bool on) => on ? _follow.attach(context) : _follow.detach();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 視窗大小變了就收起；會話切走了（保持掛載、不在眼前）也收起。
    final size = MediaQuery.sizeOf(context);
    final changed = _screen != null && _screen != size;
    _screen = size;
    if ((changed || !TickerMode.valuesOf(context).enabled) && widget.open) {
      WidgetsBinding.instance.addPostFrameCallback((_) => widget.onClose());
    }
  }

  @override
  void dispose() {
    _listen(false);
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FloatPortal.layoutBuilder(
    controller: _portal,
    onPop: widget.onClose,
    overlayChildBuilder: _layer,
    // 按鈕與小框同一組：點按鈕不算點外面（按鈕自己切換開關）。
    child: TapRegion(groupId: _group, child: widget.child),
  );

  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final width = math.min(_u(touch ? 250 : 272), info.overlaySize.width - 16 * px);
    final curve = CurvedAnimation(parent: _enter, curve: tapEase);
    return Positioned.fill(
      child: CustomSingleChildLayout(
        delegate: _Place(anchor: anchor, width: width, px: px, safe: MediaQuery.paddingOf(context)),
        child: TapRegion(
          groupId: _group,
          onTapOutside: (_) => widget.onClose(),
          // 主題寫了 --panel-backdrop 時小框後面是毛玻璃（`.turn-stats-pop`），淡入改在毛玻璃裡面（見 PanelBackdrop）。
          child: AnimatedBuilder(
            animation: curve,
            builder: (context, child) => Opacity(
              opacity: panelGlass(context) ? 1 : curve.value,
              child: Transform.translate(
                offset: Offset(0, 6 * px * (1 - curve.value)),
                child: PanelBackdrop(
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * 1.1 * px),
                  opacity: curve.value,
                  child: child!,
                ),
              ),
            ),
            child: TurnStatsBox(item: widget.item),
          ),
        ),
      ),
    );
  }
}

/// 小框放在哪：左緣對齊按鈕（左右至少留 8）；按鈕上方放得下時底邊在按鈕上面 6，不然頂邊在按鈕下面 6（不超出畫面）。
class _Place extends SingleChildLayoutDelegate {
  _Place({required this.anchor, required this.width, required this.px, required this.safe});

  final Rect anchor;
  final double width;
  final double px;
  final EdgeInsets safe;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(minWidth: width, maxWidth: width, maxHeight: constraints.maxHeight);

  @override
  Offset getPositionForChild(Size size, Size child) {
    final edge = 8 * px;
    final left = math.max(edge, math.min(anchor.left, size.width - child.width - edge));
    final top = safe.top + edge;
    final bottom = size.height - safe.bottom - edge;
    if (anchor.top - child.height - edge >= top) return Offset(left, anchor.top - 6 * px - child.height);
    return Offset(left, math.max(top, math.min(anchor.bottom + 6 * px, bottom - child.height)));
  }

  @override
  bool shouldRelayout(_Place old) => anchor != old.anchor || width != old.width || px != old.px || safe != old.safe;
}

/// 小框裡面（`.turn-stats-pop`）：寬照外面給的，留白上下 10、左右 12，1 的框、`--radius-lg` 的圓角、浮起的陰影。
class TurnStatsBox extends StatelessWidget {
  const TurnStatsBox({super.key, required this.item});

  final TurnItem item;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final tokens = item.tokens;
    final cost = item.cost;
    final at = item.at;
    final ms = item.ms;
    final tps = item.tps;
    final total = tokens == null ? 0 : tokens.input + tokens.cacheRead + tokens.cacheWrite + tokens.output;
    final prompt = tokens == null ? 0 : tokens.input + tokens.cacheRead + tokens.cacheWrite;
    final hit = tokens != null && prompt > 0 ? tokens.cacheRead / prompt : null;
    final priced = cost != null && cost > 0;
    final meta = [
      if (ms > 0) '用时 ${duration(ms)}',
      if ((tokens?.replies ?? 0) > 0) '${formatCount(tokens!.replies)} 次回复',
      if (tps != null && tps > 0) '${tps.round()} tok/s',
      if (hit != null) '缓存命中 ${formatHitRate(hit)}',
    ];
    final rows = tokens == null ? const <(String, String)>[] : _rows.where((row) => _tokensOf(tokens, row.$1) > 0);
    final muted = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    final cell = TapText.sans(11.6071, height: 17.4107);
    final head = TapText.sans(10.6786, height: 16.0179, color: c.mutedFg);
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: '这一轮的用量',
      child: Container(
        padding: EdgeInsets.symmetric(
          vertical: (UiScale.touchOf(context) ? 8.5 : 10) * px,
          horizontal: (UiScale.touchOf(context) ? 10 : 12) * px,
        ),
        // 底照 --panel-bg（主題包可以是漸層、圖檔或半透明，見 ui/theme_surface.dart）。
        decoration: surfaceDecoration(
          context,
          paint: ThemePaints.of(context).panel,
          color: c.panelBg,
          border: Border.all(color: c.border, width: px),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * 1.1 * px),
          boxShadow: theme.shadows.shadowFloat,
          inset: theme.shadows.floatInset,
        ),
        child: DefaultTextStyle.merge(
          style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 「这一轮」與完成的時刻（`.turn-stats-head`：基線對齊、兩邊排開）。
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                spacing: 8 * px,
                children: [
                  Text('这一轮', style: head.copyWith(fontWeight: tapWeight(FontWeight.w500))),
                  if (at != null) Text('${format.clock(at, clock.now().millisecondsSinceEpoch)} 完成', style: head),
                ],
              ),
              // 估算的花費（沒有價格時是 token 總數，後面寫「tokens」）；有價格時 token 總數靠右。
              if (priced || total > 0) ...[
                SizedBox(height: 4 * px),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  spacing: 6 * px,
                  children: [
                    Text(
                      priced ? formatUsd(cost) : formatTokens(total),
                      style: TapText.sans(
                        18.5714,
                        height: 27.8571,
                        weight: FontWeight.w600,
                        color: c.fg,
                        letterSpacing: -0.185714,
                      ),
                    ),
                    if (!priced) Text('tokens', style: muted),
                    if (priced && total > 0) ...[const Spacer(), Text('${formatTokens(total)} tokens', style: muted)],
                  ],
                ),
              ],
              // 用時、回覆次數、速度、快取命中：以高密度微膠囊呈現。
              if (meta.isNotEmpty) ...[
                SizedBox(height: 6 * px),
                Wrap(
                  spacing: 5 * px,
                  runSpacing: 4 * px,
                  children: [
                    for (final part in meta)
                      MetricPill(
                        text: part,
                        tone: part.startsWith('缓存命中') && (hit ?? 0) >= 0.7 ? MetricTone.brand : MetricTone.neutral,
                        compact: true,
                      ),
                  ],
                ),
              ],
              // 細隙分段條與一類一列明細。
              if (rows.isNotEmpty) ...[
                SizedBox(height: 9 * px),
                SegmentedBar(
                  height: 6.5,
                  segments: [
                    for (final (key, _) in rows)
                      BarSegment(key: key, value: _tokensOf(tokens!, key).toDouble(), color: _swatch(context, key)),
                  ],
                ),
                SizedBox(height: 6 * px),
                for (final (index, (key, label)) in rows.indexed)
                  Container(
                    height: _u(24),
                    padding: EdgeInsets.only(top: index == 0 ? 2 * px : 0),
                    alignment: Alignment.centerLeft,
                    child: Row(
                      children: [
                        Expanded(
                          child: Text.rich(
                            TextSpan(
                              children: [
                                WidgetSpan(
                                  alignment: PlaceholderAlignment.aboveBaseline,
                                  baseline: TextBaseline.alphabetic,
                                  child: Padding(
                                    padding: EdgeInsets.only(right: 7 * px),
                                    child: Container(
                                      width: 7.5 * px,
                                      height: 7.5 * px,
                                      decoration: BoxDecoration(
                                        color: _swatch(context, key),
                                        borderRadius: BorderRadius.circular(2 * px),
                                      ),
                                    ),
                                  ),
                                ),
                                TextSpan(text: label),
                              ],
                            ),
                            maxLines: 1,
                            style: cell.copyWith(color: c.fg2),
                          ),
                        ),
                        Text(
                          formatCount(_tokensOf(tokens!, key)),
                          style: cell.copyWith(color: c.fg, fontFeatures: metricTabular),
                        ),
                        if (tokens.costs case final costs?)
                          SizedBox(
                            width: 4.5 * 11.6071,
                            child: Text(
                              formatPartUsd(switch (key) {
                                'input' => costs.input,
                                'cacheRead' => costs.cacheRead,
                                'cacheWrite' => costs.cacheWrite,
                                _ => costs.output,
                              }),
                              textAlign: TextAlign.right,
                              style: cell.copyWith(color: c.mutedFg, fontFeatures: metricTabular),
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
              SizedBox(height: 8 * px),
              Text(
                priced
                    ? '按 API 标价估算，不含子代理；订阅额度不按这个计费。'
                    : tokens != null
                    ? '这一轮用到的模型不在价格表里，没有估算花费。'
                    : '这一轮没有记录到用量。',
                style: TapText.sans(10.2143, height: 15.3214, color: c.mutedFg),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
