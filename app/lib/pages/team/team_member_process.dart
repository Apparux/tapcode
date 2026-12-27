// 成員的過程：點成員卡片的「查看过程」打開，照子代理的過程頁
// （subagent_preview.dart 的 openSubagent）：電腦是置中的寬對話框（高 760），手機是從右側推入的一頁。上面一行支援同隊
// 成員過程切換下拉、成員此刻的狀態、模型與強度、上下文與額度、任務的時間，右邊「@ 发消息」「进入会话」與「⋯ → 停止当前任务」；
// 成員待批准時頂欄下附單行「等待你的批准 · 去处理 ›」；下面是成員自己的對話（唯讀，跟主對話同一個對話視圖 [TranscriptPeek]，
// 開著時跟著推送，收起時停止）。只讀紀錄，不喚醒成員。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../logic/limits.dart' show Pace;
import '../../logic/paths.dart' show isAbsolutePath, isHomeRelativePath;
import '../../logic/team.dart';
import '../../logic/team_session.dart';
import '../../logic/transcript.dart' show UserItem;
import '../../state/transcript_feed.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/sheet.dart';
import '../../ui/theme_surface.dart';
import '../../ui/toast.dart';
import '../../ui/ui_scale.dart';
import '../session/conversation.dart' show StepTarget;
import '../session/files_panel.dart' show showFilePreviewSheet;
import '../session/subagent_preview.dart' show openSubagent;
import '../session/transcript_peek.dart';
import 'team_bubble.dart' show memberStateColor;
import 'team_member_avatar.dart';
import 'team_member_status.dart';
import 'member_cli_scope.dart' show TeamMemberCliScope, memberStateText;

/// 過程頁的標題：「后端开发 · T01 补全接口」，直接訊息卡寫「后端开发 · 直接消息」。
String teamProcessTitle(TeamMember member, TeamWorkCard? card) => [
  member.displayName,
  if (card != null)
    switch (card.kind) {
      TeamWorkKind.task => [?card.taskCode, ?card.taskTitle].join(' '),
      TeamWorkKind.direct => '直接消息',
      TeamWorkKind.member => '',
    },
].where((part) => part.isNotEmpty).join(' · ');

/// 打開成員的過程。[source] 給測試換成固定的紀錄；沒給時讀成員會話的紀錄。
Future<void> openTeamMemberProcess(
  BuildContext context, {
  required ServerSpace space,
  required TeamMember member,
  TeamWorkCard? card,
  List<Pace> quota = const [],
  List<TeamMember> members = const [],
  TeamWorkCard? Function(TeamMember member)? cardOf,
  ValueChanged<TeamMember>? onMention,
  ValueChanged<String>? onStopTask,
  ValueChanged<TeamMember>? onOpenPending,
  required ValueChanged<String> onOpenSession,
  required ValueChanged<String> onMissing,
}) {
  final liveTitle = ValueNotifier<String>(teamProcessTitle(member, card));
  return showSheet<void>(
    context,
    title: liveTitle.value,
    liveTitle: liveTitle,
    wide: true,
    height: 760,
    // 推入的另一頁不在會話頁那一層裡：上下文與額度圖示要的 TeamMemberQuotaScope 自己包（照同一台伺服器讀 CPA）；成員狀態
    // 要的 TeamMemberCliScope 也自己包，並自己聽會話清單（重新連線時寫第幾次）。
    builder: (sheet) => TeamMemberQuotaScope(
      api: space.api,
      space: space,
      child: ListenableBuilder(
        listenable: space,
        builder: (context, inner) => TeamMemberCliScope(sessions: space.sessions, child: inner!),
        child: TeamMemberProcess(
          space: space,
          member: member,
          card: card,
          quota: quota,
          members: members,
          cardOf: cardOf,
          onTitleChanged: (title) => liveTitle.value = title,
          onMention: onMention == null
              ? null
              : (target) {
                  Navigator.of(sheet).maybePop();
                  onMention(target);
                },
          onStopTask: onStopTask,
          onOpenPending: onOpenPending == null
              ? null
              : (target) {
                  Navigator.of(sheet).maybePop();
                  onOpenPending(target);
                },
          onMissing: onMissing,
          onOpenSession: (id) {
            Navigator.of(sheet).maybePop();
            onOpenSession(id);
          },
        ),
      ),
    ),
  ).whenComplete(liveTitle.dispose);
}

class TeamMemberProcess extends StatefulWidget {
  const TeamMemberProcess({
    super.key,
    required this.space,
    required this.member,
    required this.onOpenSession,
    required this.onMissing,
    this.card,
    this.quota = const [],
    this.source,
    this.members = const [],
    this.cardOf,
    this.onTitleChanged,
    this.onMention,
    this.onStopTask,
    this.onOpenPending,
  });

  final ServerSpace space;
  final TeamMember member;
  final TeamWorkCard? card;
  final List<Pace> quota;
  final ValueChanged<String> onOpenSession;
  final ValueChanged<String> onMissing;

  /// 測試用的固定紀錄；沒給時讀成員會話的紀錄（[TranscriptFeed]，收起時停止）。
  final TranscriptSource? source;

  /// 同團隊已啟動的可切換成員清單（>1 人時頂欄提供成員過程切換下拉）。
  final List<TeamMember> members;

  /// 切換成員時查詢其最新工作卡以定位與更新標題。
  final TeamWorkCard? Function(TeamMember member)? cardOf;

  /// 切換成員時同步更新外層面板標題。
  final ValueChanged<String>? onTitleChanged;

  /// 右端「@ 发消息」回呼。
  final ValueChanged<TeamMember>? onMention;

  /// 「⋯ → 停止当前任务」回呼。
  final ValueChanged<String>? onStopTask;

  /// 成員待批准時點擊「等待你的批准 · 去处理 ›」回呼。
  final ValueChanged<TeamMember>? onOpenPending;

  @override
  State<TeamMemberProcess> createState() => _TeamMemberProcessState();
}

class _TeamMemberProcessState extends State<TeamMemberProcess> {
  late TeamMember _member = widget.member;
  late TeamWorkCard? _card = widget.card;
  late TranscriptSource _feed = widget.source ?? TranscriptFeed(widget.space, _member.sessionId);
  var _ownsFeed = false;
  final _target = ValueNotifier<StepTarget?>(null);

  /// 任務開始的那一則：已經找到（或不找）、往前讀了幾頁、讀不到。
  var _located = false;
  var _reads = 0;
  var _beyond = false;

  @override
  void initState() {
    super.initState();
    _ownsFeed = widget.source == null;
    _feed.addListener(_locate);
    WidgetsBinding.instance.addPostFrameCallback((_) => _locate());
  }

  @override
  void dispose() {
    _feed.removeListener(_locate);
    if (_ownsFeed) (_feed as TranscriptFeed).dispose();
    _target.dispose();
    super.dispose();
  }

  void _switchMember(TeamMember next) {
    if (next.sessionId == _member.sessionId) return;
    _feed.removeListener(_locate);
    if (_ownsFeed) (_feed as TranscriptFeed).dispose();
    final nextCard = widget.cardOf?.call(next);
    setState(() {
      _member = next;
      _card = nextCard;
      _located = false;
      _reads = 0;
      _beyond = false;
      _feed = TranscriptFeed(widget.space, next.sessionId);
      _ownsFeed = true;
    });
    _feed.addListener(_locate);
    widget.onTitleChanged?.call(teamProcessTitle(next, nextCard));
    WidgetsBinding.instance.addPostFrameCallback((_) => _locate());
  }

  /// 要捲到哪個時間之後的第一則提問：任務送達的時間，沒有時照開卡的時間（分派、你的訊息）。
  int? get _anchor {
    final card = _card;
    if (card == null) return null;
    return card.task?.deliveredAt ?? card.anchor?.createdAt ?? card.at;
  }

  void _locate() {
    if (_located || !mounted || !_feed.loaded) return;
    final anchor = _anchor;
    if (anchor == null) {
      _located = true;
      return;
    }
    final items = _feed.timeline.items;
    final first = items.whereType<UserItem>().where((item) => (item.at ?? 0) >= anchor).firstOrNull;
    final earliest = items.map((item) => item.at).nonNulls.firstOrNull;
    // 讀進來的最早一項已經比任務早（或前面沒有更早的了）：找得到就捲過去，找不到就停在最新。
    if (first != null && (earliest == null || earliest <= anchor || !_feed.more)) {
      _located = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _target.value = (item: first.key, step: '', serial: clock.now().microsecondsSinceEpoch);
      });
      return;
    }
    if (!_feed.more) {
      _located = true;
      return;
    }
    if (_feed.older) return;
    if (_reads >= 3) {
      _located = true;
      setState(() => _beyond = true);
      return;
    }
    _reads++;
    unawaited(_feed.loadOlder());
  }

  Future<void> _preview(String path, String? uuid, String? cwd) async {
    final session = _member.sessionId;
    var target = path;
    try {
      if (((uuid ?? '').isNotEmpty || (cwd ?? '').isNotEmpty) && !isAbsolutePath(path) && !isHomeRelativePath(path)) {
        final found = await widget.space.api.post<Map<String, dynamic>>(
          '/sessions/${Uri.encodeComponent(session)}/locate',
          {'path': path, if ((uuid ?? '').isNotEmpty) 'uuid': uuid, if ((cwd ?? '').isNotEmpty) 'cwd': cwd},
        );
        target = found['path'] as String? ?? path;
      }
      if (mounted) await showFilePreviewSheet(context, space: widget.space, session: session, path: target);
    } catch (error) {
      if (mounted) showToast(context, '无法预览文件', note: error.toString());
    }
  }

  void _openMemberSwitcher(BuildContext anchor) {
    final list = widget.members;
    if (list.length <= 1) return;
    final rect = overlayRect(anchor);
    showContextMenu(
      anchor,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      dropdown: true,
      items: [
        for (final item in list)
          MenuEntry(
            id: item.sessionId,
            label: item.displayName,
            hint: [
              if (item.taskCode case final code? when code.isNotEmpty) code,
              if (item.sessionId == _member.sessionId) '当前' else memberStateText(context, item),
            ].join(' · '),
            run: () => _switchMember(item),
          ),
      ],
    );
  }

  void _openOverflowMenu(BuildContext anchor, TeamMember member) {
    final taskId = member.taskId ?? _card?.taskId;
    final canStop = taskId != null && taskId.isNotEmpty && member.isWorking && widget.onStopTask != null;
    final items = <MenuEntry>[
      if (canStop)
        MenuEntry(
          id: 'stop-task',
          label: '停止当前任务',
          danger: const MenuDanger(confirm: '停止当前任务？任务将立即暂停，之后可重试或转派。', action: '停止任务'),
          run: () => widget.onStopTask!(taskId),
        ),
      if (!member.isStandby)
        MenuEntry(id: 'open-session', label: '进入完整会话', run: () => widget.onOpenSession(member.sessionId)),
    ];
    if (items.isEmpty) return;
    final rect = overlayRect(anchor);
    showContextMenu(anchor, x: rect.left, y: rect.bottom + 4, flipY: rect.top - 4, dropdown: true, items: items);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final mobile = UiScale.mobileOf(context);
    final member = _member;
    final card = _card;
    final metrics = resolveMemberMetrics(member, quota: widget.quota);
    final text = TapText.sans(11.6, height: 17.0, color: c.mutedFg);
    final time = card == null ? null : teamWorkTimeText(card, now: clock.now().millisecondsSinceEpoch);
    final model = [?metrics.model, ?metrics.effort].join(' · ');
    final canSwitch = widget.source == null && widget.members.length > 1;
    final sessionSnap = widget.space.sessions.where((s) => s.id == member.sessionId).firstOrNull;
    final waitingApproval =
        member.isWaitingApproval ||
        member.pendingApprovals > 0 ||
        (sessionSnap != null &&
            sessionSnap.status == 'running' &&
            (sessionSnap.approval != null || sessionSnap.cli?.state == 'waiting'));
    final taskId = member.taskId ?? card?.taskId;
    final canStop = taskId != null && taskId.isNotEmpty && member.isWorking && widget.onStopTask != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(16 * px, 0, 16 * px, 8 * px),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: 8 * px,
            children: [
              Expanded(
                child: Wrap(
                  spacing: 8 * px,
                  runSpacing: 4 * px,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (canSwitch)
                      Builder(
                        builder: (anchor) => TouchHitPad(
                          enabled: touch,
                          minWidth: 36,
                          minHeight: 36,
                          child: FocusTap(
                            onTap: () => _openMemberSwitcher(anchor),
                            radius: TapSizes.radiusSm * px,
                            unit: px,
                            child: Semantics(
                              container: true,
                              button: true,
                              label: '切换成员过程，当前 ${member.displayName}',
                              excludeSemantics: true,
                              child: NoSelectTap(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => _openMemberSwitcher(anchor),
                                child: Container(
                                  key: const ValueKey('process-member-switcher'),
                                  constraints: BoxConstraints(maxWidth: 132 * px),
                                  padding: EdgeInsets.symmetric(horizontal: 7 * px, vertical: 3 * px),
                                  decoration: BoxDecoration(
                                    color: c.muted,
                                    border: Border.all(color: c.border, width: px),
                                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    spacing: 5 * px,
                                    children: [
                                      TeamMemberAvatar(member: member, size: 16 * px, surface: c.muted),
                                      Flexible(
                                        child: Text(
                                          member.displayName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TapText.sans(11.6, height: 15.5, weight: FontWeight.w600, color: c.fg),
                                        ),
                                      ),
                                      TapIconView(TapIcon.chevronDown, size: 12 * px, color: c.mutedFg),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    Text(
                      memberStateText(context, member),
                      style: text.copyWith(color: memberStateColor(c, member), fontWeight: tapWeight(FontWeight.w600)),
                    ),
                    if (model.isNotEmpty) Text(model, style: TapText.mono(10.5, height: 17.0, color: c.mutedFg)),
                    TeamMemberStatusInline(member: member, quota: widget.quota),
                    ?(time == null ? null : Text(time, style: text)),
                    if (member.branch case final branch? when branch.isNotEmpty)
                      Text(branch, style: TapText.mono(10.5, height: 17.0, color: c.mutedFg)),
                  ],
                ),
              ),
              if (widget.onMention != null && !member.isLeadershipSeat)
                TapButton(label: '@ 发消息', small: true, onPressed: () => widget.onMention!(member)),
              if (!member.isStandby)
                TapButton(label: '进入会话', small: true, onPressed: () => widget.onOpenSession(member.sessionId)),
              if (canStop)
                Builder(
                  builder: (anchor) => TouchHitPad(
                    enabled: touch,
                    minWidth: 36,
                    minHeight: 36,
                    child: FocusTap(
                      onTap: () => _openOverflowMenu(anchor, member),
                      radius: TapSizes.radiusSm * px,
                      unit: px,
                      child: Semantics(
                        container: true,
                        button: true,
                        label: '更多成员过程操作',
                        excludeSemantics: true,
                        child: NoSelectTap(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => _openOverflowMenu(anchor, member),
                          child: Container(
                            padding: EdgeInsets.all(5 * px),
                            decoration: BoxDecoration(
                              color: c.muted,
                              borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                            ),
                            child: TapIconView(TapIcon.ellipsis, size: 14 * px, color: c.fg2),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (waitingApproval && widget.onOpenPending != null)
          Padding(
            padding: EdgeInsets.fromLTRB(16 * px, 0, 16 * px, 8 * px),
            child: TouchHitPad(
              enabled: touch,
              minWidth: 36,
              minHeight: 36,
              child: FocusTap(
                onTap: () => widget.onOpenPending!(member),
                radius: TapSizes.radiusSm * px,
                unit: px,
                child: Semantics(
                  container: true,
                  button: true,
                  label: '等待你的批准，去处理',
                  excludeSemantics: true,
                  child: NoSelectTap(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => widget.onOpenPending!(member),
                    child: Container(
                      key: const ValueKey('process-pending-banner'),
                      padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 6 * px),
                      decoration: BoxDecoration(
                        color: mix(c.warning, 0.12, c.panelBg),
                        border: Border.all(color: mix(c.warning, 0.35, c.border), width: px),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                      ),
                      child: Row(
                        spacing: 6 * px,
                        children: [
                          Container(
                            width: 6.5 * px,
                            height: 6.5 * px,
                            decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                          ),
                          Expanded(
                            child: Text(
                              '等待你的批准 · 去处理 ›',
                              style: TapText.sans(11.4, height: 15.5, weight: FontWeight.w600, color: c.warning),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (_beyond)
          Padding(
            padding: EdgeInsets.fromLTRB(16 * px, 0, 16 * px, 8 * px),
            child: Text('这项工作开始于更早的记录，较早的内容请进入会话查看。', style: text),
          ),
        Expanded(
          child: Container(
            margin: EdgeInsets.symmetric(horizontal: mobile ? 4 * px : 0),
            decoration: surfaceDecoration(
              context,
              paint: ThemePaints.of(context).session,
              color: c.sessionBg,
              border: Border(
                top: BorderSide(color: c.border, width: px),
              ),
            ),
            child: TranscriptPeek(
              key: ValueKey('process-feed:${member.sessionId}'),
              feed: _feed,
              cli: member.agent,
              running: member.isWorking,
              search: true,
              stepTarget: _target,
              failed: () => _feed.loaded && const {'missing', 'unsupported'}.contains(_feed.reason),
              failedText: '读不到这位成员的对话记录',
              onMissing: widget.onMissing,
              onPreview: (path, uuid, cwd) => unawaited(_preview(path, uuid, cwd)),
              onSubagent: (agent) => openSubagent(
                context,
                space: widget.space,
                session: member.sessionId,
                agent: agent,
                list: _feed,
                onMissing: widget.onMissing,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
