// 團隊的共用小件：
// 成員狀態文字的顏色、截短過的提示、暫停任務的恢復列（統籌會話頁最下面的待處理、舊的時間線共用）、成員卡片展開後有最大高度的
// 回覆（team_work_card.dart）。
import 'package:flutter/widgets.dart';

import '../../logic/team.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/markdown.dart' show MarkdownView;
import '../../ui/ui_scale.dart';
import 'team_tap.dart';

/// 成員狀態文字的顏色：休假中、等你批准、額度用完是提醒色，已暫停是危險紅，工作中是綠色，其他是說明灰。
Color memberStateColor(TapColors c, TeamMember member) {
  if (member.isOnVacation) return c.warning;
  if (member.isBlocked) return c.destructive;
  if (member.isWaitingApproval || member.isQuotaExhausted) return c.warning;
  if (member.isRunning) return c.success;
  return c.mutedFg;
}

/// 內容被截短時文末的一行淡色提示：舊的結論卡（`clipped`）、超過上限的命令（`truncated`），點了進入
/// 那位成員的會話看全文。
class TeamClippedHint extends StatelessWidget {
  const TeamClippedHint({super.key, required this.onOpen});

  final VoidCallback? onOpen;

  static const text = '内容已截断，进入会话查看全文';

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return SelectionContainer.disabled(
      child: Align(
        alignment: Alignment.centerLeft,
        child: TeamTap(
          label: text,
          onTap: onOpen,
          radius: TapSizes.radiusSm * k,
          minSize: UiScale.touchOf(context) ? 32 : null,
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 1 * k),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4 * k,
              children: [
                TapIconView(TapIcon.externalLink, size: 11.5 * k, color: c.mutedFg),
                Text(text, style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 暫停任務的恢復列：「任务已暂停」與「重试此任务」「转派给其他成员」「不再处理」（時間線舊卡片與成員氣泡共用）。
class TeamTaskRecoveryRow extends StatelessWidget {
  const TeamTaskRecoveryRow({
    super.key,
    required this.taskId,
    required this.taskAction,
    required this.onRetryTask,
    required this.onReassignTask,
    this.onCancelTask,
    this.label = '任务已暂停',
    this.note,
  });

  final String taskId;

  /// 這個任務正在處理的動作（`retry`、`reassign`、`stop`、`cancel`）：那一顆轉圈，其他的按不下。
  final String? taskAction;
  final ValueChanged<String> onRetryTask;
  final void Function(BuildContext anchor, String taskId) onReassignTask;

  /// 後端沒有取消接口時是 null，不放「不再处理」。
  final ValueChanged<String>? onCancelTask;

  /// 第一行（舊卡片寫「任务已暂停」，氣泡裡寫任務的代號與標題）。
  final String label;

  /// 第二行的說明（為什麼暫停；氣泡裡用）。
  final String? note;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final acting = taskAction != null;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
      decoration: BoxDecoration(
        color: mix(c.destructive, 0.08, c.bg),
        border: Border.all(color: mix(c.destructive, 0.3, c.border), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Wrap(
            spacing: 8 * k,
            runSpacing: 6 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Text(
                label,
                style: TapText.sans(11.6, weight: FontWeight.w600, color: c.destructive),
              ),
              Wrap(
                spacing: 8 * k,
                runSpacing: 6 * k,
                children: [
                  TapButton(
                    label: '重试此任务',
                    small: true,
                    primary: true,
                    busy: taskAction == 'retry',
                    onPressed: acting ? null : () => onRetryTask(taskId),
                  ),
                  Builder(
                    builder: (anchor) => TapButton(
                      label: '转派给其他成员',
                      small: true,
                      busy: taskAction == 'reassign',
                      onPressed: acting ? null : () => onReassignTask(anchor, taskId),
                    ),
                  ),
                  if (onCancelTask case final cancel?)
                    TapButton(
                      label: '不再处理',
                      small: true,
                      busy: taskAction == 'cancel',
                      onPressed: acting ? null : () => cancel(taskId),
                    ),
                ],
              ),
            ],
          ),
          if (note case final text? when text.trim().isNotEmpty)
            Text(text.trim(), style: TapText.sans(11.6, height: 17.0, color: c.fg2)),
        ],
      ),
    );
  }
}

/// 氣泡裡的回覆：有最大高度，超出在氣泡裡捲動；一開始停在最新的一則，新的回覆進來時捲到最新，往上捲過就不自動捲
/// （捲回最底下後再恢復）。
class TeamBubbleReplies extends StatefulWidget {
  const TeamBubbleReplies({super.key, required this.entries, required this.maxHeight, this.onOpenSession});

  final List<TeamBubbleEntry> entries;
  final double maxHeight;

  /// 截短過的內容點「进入会话查看全文」時打開那位成員的會話。
  final VoidCallback? onOpenSession;

  @override
  State<TeamBubbleReplies> createState() => _TeamBubbleRepliesState();
}

class _TeamBubbleRepliesState extends State<TeamBubbleReplies> {
  final _scroll = ScrollController();

  /// 跟著最新的回覆（使用者往上捲過就是 false）。
  var _follow = true;

  @override
  void initState() {
    super.initState();
    _toLatest();
  }

  @override
  void didUpdateWidget(covariant TeamBubbleReplies old) {
    super.didUpdateWidget(old);
    final grew =
        widget.entries.length != old.entries.length ||
        (widget.entries.isNotEmpty &&
            old.entries.isNotEmpty &&
            (widget.entries.last.event.seq != old.entries.last.event.seq ||
                widget.entries.last.event.text != old.entries.last.event.text));
    if (grew && _follow) _toLatest();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _toLatest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  bool _onScroll(ScrollNotification note) {
    // 只看使用者自己捲的（拖動、滾輪）：程式捲到最新不改變跟不跟。
    if (note is UserScrollNotification || (note is ScrollUpdateNotification && note.dragDetails != null)) {
      final m = note.metrics;
      _follow = m.pixels >= m.maxScrollExtent - 12;
    } else if (note is ScrollEndNotification) {
      final m = note.metrics;
      if (m.pixels >= m.maxScrollExtent - 12) _follow = true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight),
      child: NotificationListener<ScrollNotification>(
        onNotification: _onScroll,
        child: SingleChildScrollView(
          controller: _scroll,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10 * k,
            children: [
              for (final entry in widget.entries)
                Column(
                  key: ValueKey<int>(entry.event.seq),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 4 * k,
                  children: [
                    if (entry.event.text.isNotEmpty) MarkdownView(entry.event.text, codeBlockTools: true),
                    if (teamFilesLabel(entry.conclusion ?? entry.event) case final files?)
                      SelectionContainer.disabled(
                        child: Text(files, style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
                      ),
                    // 舊的結論卡被後端截短過（照全文顯示的回覆不會有）：文末提示進入會話看全文。
                    if (entry.event.clipped || entry.event.payload['truncated'] == true)
                      TeamClippedHint(onOpen: widget.onOpenSession),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}
