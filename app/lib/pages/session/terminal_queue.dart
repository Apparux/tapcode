// 看終端時的排隊提示：CLI 工作中送出的訊息先在執行內核的佇列裡等這一輪結束，終端上沒有任何呈現。看終端時輸入卡下方的狀態列
// 多一顆「排队 N 条」（僅有自動來源時依種類為「团队通知／团队任务／团队消息 N 条」）小膠囊（電腦與手機一樣，直接鍵入、
// 輸入卡收起時狀態列照樣在），點開在膠囊上方浮出小框：一併列出 ⚡ 待插入的訊息與排隊中的使用者訊息（排除已轉為待插入的同一
// 則，避免重複計數），CLI 工作中對等待中的排隊訊息給「插入当前回合」，有待送或失敗的團隊通知／團隊任務時在底部說明並於失敗
// 時以危險紅提醒至對話處理。既不改終端的列數，也不蓋住終端。全部清空後膠囊收起。
import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../logic/queue_source.dart';
import '../../logic/steer.dart' show PendingSteer;
import '../../logic/team_session.dart' show LeaderPromptKind, leaderPrompt;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/status_popover.dart' show PopHead;

final _queueBriefSpaces = RegExp(r'\s+');

/// 一則的摘要：空白併成一個，最多 40 字。
String queueBrief(String text) {
  // 統籌與成員會話排隊的訊息前面可能接著團隊說明，摘要與對話氣泡一樣只取使用者的原文。
  final parsed = leaderPrompt(text, allowMemberLine: true, strictSystem: true);
  final body = parsed.kind == LeaderPromptKind.withPreface ? parsed.body : text;
  final line = body.replaceAll(_queueBriefSpaces, ' ').trim();
  return line.runes.length > 40 ? '${String.fromCharCodes(line.runes.take(40))}…' : line;
}

/// 從使用者佇列中排除已有相同 `fromQueueId` 待插入的那幾則，避免點擊「插入当前回合」後在 `sending` 期間同一則算成兩條、列出兩次。
List<QueuedMessage> terminalUserQueue(List<QueuedMessage> queue, List<PendingSteer> inserts) {
  final users = userQueue(queue);
  if (inserts.isEmpty) return users;
  final promoted = {
    for (final steer in inserts)
      if (steer.fromQueueId != null) steer.fromQueueId!,
  };
  if (promoted.isEmpty) return users;
  return [
    for (final item in users)
      if (!promoted.contains(item.id)) item,
  ];
}

/// 僅有團隊自動訊息時膠囊的短標：單一種類用「团队通知／团队任务 N 条」，混合或未知用「团队消息 N 条」。
String teamQueueChipLabel(List<QueuedMessage> team) {
  final nouns = {for (final item in team) teamNoun(item)};
  final noun = nouns.length == 1 ? nouns.single : '团队消息';
  return '$noun ${team.length} 条';
}

/// 小框的標題：幾條（計入 ⚡ 待插入且去重）、何時發送（使用者第一則失敗或自動訊息硬失敗擋住時寫明原因；僅有自動訊息時照種類寫）。
String terminalQueueHead({
  required List<QueuedMessage> queue,
  List<PendingSteer> inserts = const [],
  required bool working,
  required bool waiting,
}) {
  final items = terminalUserQueue(queue, inserts);
  final team = teamQueue(queue);
  final mineCount = items.length + inserts.length;
  if (mineCount == 0 && team.isNotEmpty) {
    final failedCount = team.where((item) => item.state == 'failed').length;
    final counts = teamCounts(team);
    final status = failedCount == 0
        ? '待送达'
        : failedCount == team.length
        ? '发送失败'
        : '$failedCount 条发送失败';
    return '$counts · $status';
  }
  if (items.isEmpty && inserts.isNotEmpty) {
    return '排队 ${inserts.length} 条 · 插入当前回合';
  }
  final blocker = teamBlocker(queue);
  final when = items.firstOrNull?.state == 'failed'
      ? '第 1 条发送失败，后面的消息暂不发送'
      : blocker != null
      ? '${teamNoun(blocker)}发送失败，处理后再发'
      : working
      ? '本轮结束后依次发送'
      : waiting
      ? '回应后发送'
      : '即将发送';
  return '排队 $mineCount 条 · $when';
}

/// 點開終端狀態列排隊膠囊浮出的小框：先列 ⚡ 待插入，再列去重後的排隊使用者訊息，CLI 工作中等待中的給「插入当前回合」，
/// 有待送或失敗的團隊通知／團隊任務時在底部註明種類、條數與失敗提示。
class TerminalQueueList extends StatelessWidget {
  const TerminalQueueList({
    super.key,
    required this.queue,
    this.inserts = const [],
    required this.working,
    required this.waiting,
    required this.busy,
    required this.onSteer,
    this.onOpenChat,
  });

  final List<QueuedMessage> queue;

  /// ⚡ 正在插入當前回合的待落地訊息（`SteerWatch.inserts`）。
  final List<PendingSteer> inserts;
  final bool working;
  final bool waiting;

  /// 正在處理（插入）的那一則。
  final String? busy;
  final ValueChanged<QueuedMessage> onSteer;

  /// 切回對話視圖處理編輯、刪除或失敗重發；提供時將底部提示改為可點擊的「前往对话处理」。
  final VoidCallback? onOpenChat;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final items = terminalUserQueue(queue, inserts);
    final team = teamQueue(queue);
    final hasMine = inserts.isNotEmpty || items.isNotEmpty;
    final teamFailed = [
      for (final item in team)
        if (item.state == 'failed') item,
    ];
    final noteStyle = TapText.sans(10.6786, height: 16.0179, color: c.mutedFg);
    final openChat = onOpenChat;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PopHead(terminalQueueHead(queue: queue, inserts: inserts, working: working, waiting: waiting)),
        if (hasMine)
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: 4 * 34 * k),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final steer in inserts) _SteerRow(steer: steer),
                  for (final item in items)
                    _Row(
                      item: item,
                      canSteer: working && (item.state ?? 'pending') == 'pending',
                      waiting: waiting,
                      busy: busy == item.id,
                      onSteer: () => onSteer(item),
                    ),
                ],
              ),
            ),
          ),
        if (items.isNotEmpty)
          Padding(
            padding: EdgeInsets.fromLTRB(8 * k, 4 * k, 8 * k, team.isEmpty ? 6 * k : 2 * k),
            child: openChat != null
                ? Row(
                    spacing: 6 * k,
                    children: [
                      Expanded(child: Text('编辑、删除与重发请在对话中处理', style: noteStyle)),
                      TapTextButton(
                        label: '前往对话处理',
                        icon: TapIcon.messageSquare,
                        size: 11.1429,
                        padding: 6 * k,
                        onPressed: openChat,
                      ),
                    ],
                  )
                : Text('编辑、删除与重发请在对话中处理', style: noteStyle),
          ),
        if (team.isNotEmpty)
          Padding(
            padding: EdgeInsets.fromLTRB(8 * k, hasMine ? 2 * k : 6 * k, 8 * k, 6 * k),
            child: openChat != null && (!hasMine || teamFailed.isNotEmpty)
                ? Row(
                    spacing: 6 * k,
                    children: [
                      Expanded(
                        child: Text(
                          !hasMine
                              ? '详情与重发请在对话中处理'
                              : teamFailed.length == team.length
                              ? '另有${teamCounts(team)}发送失败，请在对话中处理'
                              : '另有${teamCounts(team)}（其中 ${teamFailed.length} 条发送失败），请在对话中处理',
                          style: hasMine && teamFailed.isNotEmpty
                              ? noteStyle.copyWith(color: c.destructive)
                              : noteStyle,
                        ),
                      ),
                      TapTextButton(
                        label: '前往对话处理',
                        icon: TapIcon.messageSquare,
                        size: 11.1429,
                        padding: 6 * k,
                        onPressed: openChat,
                      ),
                    ],
                  )
                : Text(
                    !hasMine
                        ? '详情与重发请在对话中处理'
                        : teamFailed.isEmpty
                        ? '另有${teamCounts(team)}待送达'
                        : teamFailed.length == team.length
                        ? '另有${teamCounts(team)}发送失败，请在对话中处理'
                        : '另有${teamCounts(team)}（其中 ${teamFailed.length} 条发送失败），请在对话中处理',
                    style: hasMine && teamFailed.isNotEmpty ? noteStyle.copyWith(color: c.destructive) : noteStyle,
                  ),
          ),
      ],
    );
  }
}

/// ⚡ 待插入當前回合的一列：品牌色閃電與「插入当前回合」（與對話氣泡標示一致），後接訊息摘要。
class _SteerRow extends StatelessWidget {
  const _SteerRow({required this.steer});

  final PendingSteer steer;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final text = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    return Container(
      constraints: BoxConstraints(minHeight: 32 * k),
      padding: EdgeInsets.fromLTRB(8 * k, 2 * k, 8 * k, 2 * k),
      child: Row(
        children: [
          TapIconView(TapIcon.zap, size: 13 * k, color: c.brand),
          SizedBox(width: 4 * k),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '插入当前回合',
                    style: text.copyWith(fontWeight: tapWeight(FontWeight.w500), color: c.brand),
                  ),
                  WidgetSpan(child: SizedBox(width: 6 * k)),
                  TextSpan(text: queueBrief(steer.text)),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text,
            ),
          ),
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.item,
    required this.canSteer,
    required this.waiting,
    required this.busy,
    required this.onSteer,
  });

  final QueuedMessage item;
  final bool canSteer;
  final bool waiting;
  final bool busy;
  final VoidCallback onSteer;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final failed = item.state == 'failed';
    final sending = item.state == 'sending';
    final text = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    return Container(
      constraints: BoxConstraints(minHeight: 32 * k),
      padding: EdgeInsets.fromLTRB(8 * k, 2 * k, 4 * k, 2 * k),
      child: Row(
        children: [
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  if (failed || sending) ...[
                    TextSpan(
                      text: failed ? '发送失败' : '发送中',
                      style: text.copyWith(fontWeight: tapWeight(FontWeight.w500), color: failed ? c.destructive : c.mutedFg),
                    ),
                    WidgetSpan(child: SizedBox(width: 6 * k)),
                  ],
                  TextSpan(text: queueBrief(item.text)),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text,
            ),
          ),
          if (canSteer) ...[
            SizedBox(width: 6 * k),
            TapButton(
              label: '插入当前回合',
              icon: TapIcon.zap,
              small: true,
              busy: busy,
              onPressed: waiting || busy ? null : onSteer,
            ),
          ],
        ],
      ),
    );
  }
}
