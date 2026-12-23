// 右側欄的「子代理」。對應 web/src/SubagentsPanel.tsx 與 subagents.css 的 .agents-*、.details-agent*：這段對話開過的子代理，
// 照建立的時間從新到舊排、按日期分組，卡片右上角是建立的時刻（進行中的有跳動的點）；點一個在這一頁看它的過程（電腦上
// 右側欄暫時放寬，上面一列返回清單；手機上標題列返回）。過程那一頁的內容是 subagent_preview.dart 的 SubagentBody。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../logic/format.dart' show dayLabel, hourMinute;
import '../../logic/subagents.dart';
import '../../logic/transcript.dart' show duration;
import '../../state/subagent_feed.dart';
import '../../state/transcript_feed.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/press_fill.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';
import 'subagent_preview.dart' show SubagentBody;
import 'subagent_state.dart' show SubagentStatePill;

/// 建立的時刻（沒有開始時間時看最後更新）。
int? agentCreatedAt(Subagent agent) => agent.startedAt ?? agent.updatedAt;

/// 照建立的時間從新到舊、按日期分組（網頁端 subagents.ts 的 agentsByDay）。
List<({String key, String label, List<Subagent> agents})> agentsByDay(List<Subagent> list, int now) {
  final sorted = [...list]..sort((a, b) => (agentCreatedAt(b) ?? 0).compareTo(agentCreatedAt(a) ?? 0));
  final days = <({String key, String label, List<Subagent> agents})>[];
  for (final agent in sorted) {
    final at = agentCreatedAt(agent);
    final date = at == null ? null : DateTime.fromMillisecondsSinceEpoch(at);
    final key = date == null ? 'unknown' : '${date.year}-${date.month}-${date.day}';
    if (days.lastOrNull?.key != key) {
      days.add((key: key, label: at == null ? '时间不明' : dayLabel(at, now), agents: []));
    }
    days.last.agents.add(agent);
  }
  return days;
}

class SubagentsPanel extends StatefulWidget {
  const SubagentsPanel({
    super.key,
    required this.space,
    required this.session,
    required this.list,
    required this.open,
    required this.sheet,
    required this.onOpen,
    required this.onMissing,
  });

  final ServerSpace space;
  final String session;

  /// 會話的對話（子代理清單在它的 subagents）。
  final TranscriptSource list;

  /// 正在看過程的子代理 id。
  final String? open;
  final bool sheet;
  final ValueChanged<String?> onOpen;
  final ValueChanged<String> onMissing;

  @override
  State<SubagentsPanel> createState() => _SubagentsPanelState();
}

class _SubagentsPanelState extends State<SubagentsPanel> {
  SubagentFeed? _feed;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _follow();
  }

  @override
  void didUpdateWidget(SubagentsPanel old) {
    super.didUpdateWidget(old);
    _follow();
  }

  /// 打開一個子代理時才讀它的紀錄，收起時停止。
  void _follow() {
    final feed = _feed;
    if (feed == null && widget.open == null) return;
    if (feed != null &&
        feed.agent == widget.open &&
        feed.session == widget.session &&
        identical(feed.space, widget.space) &&
        identical(feed.parent, widget.list)) {
      return;
    }
    _feed?.dispose();
    _feed = widget.open == null ? null : SubagentFeed(widget.space, widget.session, widget.open!, parent: widget.list);
  }

  @override
  void dispose() {
    _feed?.dispose();
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final list = widget.list.subagents;
    final open = widget.open;
    final feed = _feed;
    if (open != null && feed != null) {
      final agent = list.where((item) => item.id == open).firstOrNull;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!widget.sheet)
            Container(
              constraints: BoxConstraints(minHeight: 38 * 13 / 14),
              padding: EdgeInsets.fromLTRB(6 * k, 0, 12 * k, 0),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: c.border, width: 1 * k),
                ),
              ),
              child: Row(
                children: [
                  Semantics(
                    container: true,
                    button: true,
                    label: '全部子代理',
                    onTap: () => widget.onOpen(null),
                    excludeSemantics: true,
                    // `.agents-back .text-button`：按著時品牌色薄染的底、字與箭頭從 --fg-2 換成 --fg（`:active`）。
                    child: PressFill(
                      onTap: () => widget.onOpen(null),
                      builder: (context, down) {
                        final ink = down ? c.fg : c.fg2;
                        return SizedBox(
                          height: 31.6,
                          child: Row(
                            children: [
                              TapIconView(TapIcon.chevronLeft, size: 15 * k, color: ink),
                              SizedBox(width: 2 * k),
                              Text('全部子代理', style: TapText.sans(11.6071, height: 17.4, color: ink)),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                  if ((agent?.description ?? '').isNotEmpty) ...[
                    SizedBox(width: 8 * k),
                    Expanded(
                      child: Text(
                        agent!.description,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.6071, height: 17.4, color: c.mutedFg),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          Expanded(
            child: SubagentBody(
              key: ObjectKey(feed),
              space: widget.space,
              session: widget.session,
              id: open,
              list: widget.list,
              feed: feed,
              onMissing: widget.onMissing,
              onSubagent: (next) => widget.onOpen(next.id),
              inspector: true,
            ),
          ),
        ],
      );
    }
    final running = list.where((agent) => agent.state == SubagentState.running).length;
    // 進行中的每秒更新用時，其餘半分鐘一次。
    _tick?.cancel();
    _tick = Timer(Duration(milliseconds: running > 0 ? 1000 : 30000), () {
      if (mounted) setState(() {});
    });
    final now = clock.now().millisecondsSinceEpoch;
    if (list.isEmpty) {
      return Padding(
        padding: EdgeInsets.symmetric(vertical: 48 * k, horizontal: 16 * k),
        child: Text(
          '这段对话还没有用过子代理',
          textAlign: TextAlign.center,
          style: TapText.sans(12.0714, height: 18.1, color: c.mutedFg),
        ),
      );
    }
    final bottom = widget.sheet ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(16 * k, 14 * k, 16 * k, bottom > 24 ? bottom : 24 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(2 * k, 0, 2 * k, 8 * k),
            child: Text(
              '${running > 0 ? '$running 个进行中 · ' : ''}共 ${list.length} 个',
              style: TapText.sans(11.1429, height: 16.7, color: c.mutedFg),
            ),
          ),
          for (final (index, day) in agentsByDay(list, now).indexed) ...[
            if (index > 0) SizedBox(height: 16 * k),
            Padding(
              padding: EdgeInsets.fromLTRB(2 * k, 0, 2 * k, 7 * k),
              child: Semantics(
                header: true,
                child: Text(
                  day.label,
                  style: TapText.sans(11.1429, height: 16.7, weight: FontWeight.w600, color: c.fg2),
                ),
              ),
            ),
            for (final (row, agent) in day.agents.indexed) ...[
              if (row > 0) SizedBox(height: 6 * k),
              _AgentRow(agent: agent, now: now, onOpen: () => widget.onOpen(agent.id)),
            ],
          ],
        ],
      ),
    );
  }
}

/// 一個子代理（`.details-agent`）：機器人圖示、標題與狀態、建立的時刻（靠右），說明（最多兩行），工具次數與用時；進行中的
/// 框帶一點品牌色。
class _AgentRow extends StatefulWidget {
  const _AgentRow({required this.agent, required this.now, required this.onOpen});

  final Subagent agent;
  final int now;
  final VoidCallback onOpen;

  @override
  State<_AgentRow> createState() => _AgentRowState();
}

class _AgentRowState extends State<_AgentRow> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final agent = widget.agent;
    final elapsed = agentElapsed(agent, widget.now);
    final running = agent.state == SubagentState.running;
    final meta = '${agent.tools} 次工具${elapsed >= 1000 ? ' · ${duration(elapsed)}' : ''}';
    final lit = _over && !UiScale.touchOf(context);
    return FocusTap(
      onTap: widget.onOpen,
      radius: TapSizes.radiusMd * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: [
          agentTitle(agent),
          subagentStateLabel[agent.state]!,
          agent.description.isEmpty ? '（没有说明）' : agent.description,
          meta,
        ].join('，'),
        onTap: widget.onOpen,
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onOpen,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 9 * k),
              decoration: BoxDecoration(
                color: lit ? c.muted : c.panelBg,
                border: Border.all(color: running ? mix(c.brand, 0.35, c.border) : c.border, width: 1 * k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: 2 * k),
                    child: TapIconView(TapIcon.bot, size: 14 * k, color: c.brand),
                  ),
                  SizedBox(width: 9 * k),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            // 標題放不下時收成省略號，狀態膠囊跟著它；時刻靠右。
                            Expanded(
                              child: Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      agentTitle(agent),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TapText.sans(11.6071, height: 17.4, weight: FontWeight.w600, color: c.fg),
                                    ),
                                  ),
                                  SizedBox(width: 7 * k),
                                  SubagentStatePill(state: agent.state),
                                ],
                              ),
                            ),
                            if (agent.startedAt != null)
                              Text(
                                hourMinute(agent.startedAt!),
                                style: TapText.sans(10.6786, height: 16, color: c.mutedFg),
                              ),
                          ],
                        ),
                        SizedBox(height: 2 * k),
                        Text(
                          agent.description.isEmpty ? '（没有说明）' : agent.description,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(11.6071, height: 11.6071 * 1.45, color: c.fg2),
                        ),
                        SizedBox(height: 2 * k),
                        Text(meta, style: TapText.sans(10.6786, height: 16, color: c.mutedFg)),
                      ],
                    ),
                  ),
                  SizedBox(width: 9 * k),
                  Padding(
                    padding: EdgeInsets.only(top: 18 * k),
                    child: TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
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
