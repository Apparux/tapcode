// 會話用量：這個會話綁定過的每段 CLI 對話（含子代理）依 API 標價估算的花費與 token 數。開著面板時，對話有新內容後端就把
// 新的統計推過來（不輪詢，見 lib/state/session_usage.dart），畫面不閃；手動重新統計時才降低不透明度。對應
// web/src/SessionUsageSheet.tsx，沿用用量統計的合計卡、清單與細長條（usage_sheet.dart）；數字照網頁端手機版量的
// （app/tool/spec/pages.mjs 的 susage 情境）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../logic/agent_kinds.dart' show cliNames;
import '../logic/usage.dart';
import '../state/session_usage.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/metric_cards.dart';
import '../ui/sheet.dart';
import '../ui/ui_scale.dart';
import 'usage_sheet.dart';

/// 依 API 標價估算的費用；這一項查不到價格時是「无标价」。
String _costText(UsageTokens item) => item.costUsd != null ? formatUsd(item.costUsd!) : '无标价';

/// 打開「会话用量」（頂欄「⋯」的「会话用量」、「管理会话」的「用量」）。[feed] 是打開它的那一頁已經在讀的一份（共用），
/// 沒給時自己開一份、收起時收掉。
Future<void> showSessionUsageSheet(
  BuildContext context, {
  required ServerSpace space,
  required String sessionId,
  required String title,
  SessionUsageFeed? feed,
}) async {
  final own = feed == null ? SessionUsageFeed(space, sessionId) : null;
  await showSheet<void>(
    context,
    title: '会话用量',
    builder: (context) => SessionUsageSheet(feed: feed ?? own!, title: title),
  );
  if (own != null) Timer(const Duration(milliseconds: 400), own.dispose);
}

class SessionUsageSheet extends StatefulWidget {
  const SessionUsageSheet({super.key, required this.feed, required this.title, this.now});

  final SessionUsageFeed feed;
  final String title;

  /// 測試用：固定「現在」（對話的相對時間）。
  final int? now;

  @override
  State<SessionUsageSheet> createState() => _SessionUsageSheetState();
}

class _SessionUsageSheetState extends State<SessionUsageSheet> {
  /// 手動重新統計：降低不透明度、讀不到時顯示錯誤（背景更新失敗時保留目前的數字）。
  var _manual = false;

  Future<void> _retry() async {
    setState(() => _manual = true);
    await widget.feed.fetch();
    if (mounted) setState(() => _manual = false);
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final bottom = UiScale.mobileOf(context) ? MediaQuery.paddingOf(context).bottom : 0.0;
    return ListenableBuilder(
      listenable: widget.feed,
      builder: (context, _) {
        final feed = widget.feed;
        final shown = feed.report;
        final error = feed.error != null && (_manual || shown == null) ? feed.error! : '';
        final Widget body;
        if (shown != null) {
          body = _SessionUsage(
            report: shown,
            title: widget.title,
            loading: _manual && feed.fetching,
            error: error,
            onReload: _retry,
            now: widget.now,
          );
        } else if (error.isNotEmpty) {
          body = UsageState.error(error: error, onRetry: _retry);
        } else {
          body = const UsageState.loading();
        }
        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(20 * k, 0, 20 * k, 20 * k + bottom),
          child: DefaultTextStyle.merge(
            style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
            child: body,
          ),
        );
      },
    );
  }
}

class _SessionUsage extends StatelessWidget {
  const _SessionUsage({
    required this.report,
    required this.title,
    required this.loading,
    required this.error,
    required this.onReload,
    this.now,
  });

  final SessionUsageReport report;
  final String title;
  final bool loading;
  final String error;
  final Future<void> Function() onReload;
  final int? now;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final tokens = totalTokens(report.total);
    // 完全查不到價格時，清單改以 token 數為主。
    final priced = report.total.costUsd != null;
    final replies = report.byModel.fold<int>(0, (sum, model) => sum + model.messages);
    Widget faded(Widget child) => AnimatedOpacity(opacity: loading ? 0.55 : 1, duration: TapMotion.fast, child: child);
    final blocks = <(double, Widget)>[
      (0, UsageMeta(text: title, loading: loading, onReload: () => unawaited(onReload()))),
      if (error.isNotEmpty) (8, faded(FormError(error))),
      if (tokens > 0) ...[
        (
          error.isNotEmpty ? 18 : 8,
          faded(
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  Expanded(
                    child: UsageTotal(
                      icon: TapIcon.receipt,
                      label: '估算花费',
                      value: _costText(report.total),
                      note: '${formatCount(replies)} 次回复',
                      series: const [],
                      accent: c.brand,
                    ),
                  ),
                  Expanded(
                    child: UsageTotal(
                      icon: TapIcon.layers,
                      label: '总 token',
                      value: formatTokens(tokens),
                      note: formatCount(tokens),
                      series: const [],
                      accent: c.brand,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        (18, faded(_TokenParts(tokens: report.total))),
        if (report.byModel.isNotEmpty) (18, faded(_ModelRows(models: report.byModel, priced: priced))),
        if (report.conversations.length > 1)
          (
            18,
            faded(
              _ConversationRows(conversations: report.conversations, now: now ?? report.generatedAt, priced: priced),
            ),
          ),
        // `.session-usage-note`：往上收 6。
        (
          12,
          faded(
            Text(
              '按 API 标价逐条估算，含子代理；订阅额度不按此计费。${report.costPartial ? '部分模型不在价格表里，花费偏低。' : ''}',
              style: TapText.sans(10.6786, height: 17.0857, color: c.mutedFg),
            ),
          ),
        ),
      ] else
        (error.isNotEmpty ? 18 : 8, faded(UsageEmpty(text: '这个会话还没有用量记录。', note: '只统计 ${cliNames(' 与 ')} 自己保存的对话记录。'))),
    ];
    return Padding(
      padding: EdgeInsets.only(top: 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (gap, child) in blocks) ...[if (gap > 0) SizedBox(height: gap * k), child],
        ],
      ),
    );
  }
}

/// 四種 token 的多色細隙堆疊條 ＋ 2×2 高資訊密度圖例（含各自數量與佔比）。
class _TokenParts extends StatelessWidget {
  const _TokenParts({required this.tokens});

  final UsageTokens tokens;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final parts = tokenParts(tokens);
    final total = totalTokens(tokens);
    return UsageSection(
      title: 'Token 构成',
      icon: TapIcon.layers,
      trailing: Text(
        '${formatTokens(total)} tokens',
        style: TapText.sans(
          11.1429,
          height: 15.5,
          weight: FontWeight.w500,
          color: c.fg2,
        ).copyWith(fontFeatures: metricTabular),
      ),
      children: [
        SegmentedBar(
          height: 8,
          segments: [
            for (final part in parts)
              BarSegment(key: part.key, value: part.value.toDouble(), color: metricPartColor(context, part.key)),
          ],
        ),
        LegendGrid(
          items: [
            for (final part in parts)
              LegendItem(
                key: part.key,
                label: part.label,
                value: formatTokens(part.value),
                share: formatShare(part.share),
                color: metricPartColor(context, part.key),
              ),
          ],
        ),
      ],
    );
  }
}

/// 有標價時依花費排序，否則照後端的 token 數排序。
class _ModelRows extends StatelessWidget {
  const _ModelRows({required this.models, required this.priced});

  final List<UsageModel> models;
  final bool priced;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final sorted = [...models];
    if (priced) {
      sorted.sort((a, b) {
        final order = (b.costUsd ?? 0).compareTo(a.costUsd ?? 0);
        return order != 0 ? order : totalTokens(b).compareTo(totalTokens(a));
      });
    }
    return UsageSection(
      title: '按模型',
      icon: TapIcon.sparkles,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 9 * k,
          children: [
            for (final model in sorted)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  UsageLine(
                    name: model.model.isEmpty ? '未知模型' : model.model,
                    mono: true,
                    value: priced ? _costText(model) : formatTokens(totalTokens(model)),
                  ),
                  UsageFoot(
                    [
                      '${formatCount(model.messages)} 次回复',
                      if (priced) '${formatTokens(totalTokens(model))} tokens',
                    ].join(' · '),
                  ),
                ],
              ),
          ],
        ),
      ],
    );
  }
}

/// 依綁定的先後：在 CLI 裡 /clear 之後的新對話排在後面。
class _ConversationRows extends StatelessWidget {
  const _ConversationRows({required this.conversations, required this.now, required this.priced});

  final List<UsageSession> conversations;
  final int now;
  final bool priced;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return UsageSection(
      title: '对话',
      icon: TapIcon.messageSquareText,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            for (final conversation in conversations)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  UsageLine(
                    name: (conversation.title ?? '').isNotEmpty
                        ? conversation.title!
                        : '未命名对话 ${conversation.sessionId.substring(0, math.min(8, conversation.sessionId.length))}',
                    value: priced ? _costText(conversation) : formatTokens(totalTokens(conversation)),
                  ),
                  UsageFoot(
                    [
                      timeAgo(conversation.updatedAt, now),
                      if (priced) '${formatTokens(totalTokens(conversation))} tokens',
                    ].join(' · '),
                  ),
                ],
              ),
          ],
        ),
      ],
    );
  }
}
