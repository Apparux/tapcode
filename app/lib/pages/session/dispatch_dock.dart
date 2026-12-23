// 輸入卡上方的「派出去的任务」：從這個會話派出去的會話（見 lib/logic/dispatch.dart），一個一列：在做什麼（跟會話欄同
// 一個寫法，做完了寫最後說的話）、在自己的 worktree 裡改了幾個檔案與加減幾行；點那一列切過去，「看改动」、「审查」、
// 「合并…」（沿用 worktree 的合併畫面）、做完了的「收起」（隱藏那個會話，可以在「已隐藏」找回；CLI 還開著的先確認，
// 會一起結束）。標題列可以收起，只寫一共幾個、幾個還在做。「顺便问」分出去的也列在這裡（見 lib/logic/aside.dart）：
// 做完了把回答寫在那一列底下，不用切過去看。交叉審查也列在被審查的會話這裡：做完了讀它寫的意見（放進「改动」裡的行內
// 評論，lib/state/review_outcomes.dart），寫幾條意見、「看意见」「交给它修」；任務最近的一次審查寫在那一列的第三行。
// 對應 web/src/DispatchDock.tsx，樣式照 dispatch.css；數字照網頁端手機版量的（app/tool/spec/pages.mjs 的 dock 情境）。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart';
import '../../logic/agent_kinds.dart';
import '../../logic/aside.dart';
import '../../logic/cross_review.dart';
import '../../logic/dispatch.dart';
import '../../logic/format.dart' hide clock;
import '../../logic/git.dart' show BranchChanges;
import '../../logic/session_list.dart' show latestOf;
import '../../logic/subagents.dart';
import '../../logic/worktree.dart';
import '../../state/prefs.dart';
import '../../state/review_outcomes.dart';
import '../../state/transcript_feed.dart' show TranscriptSource;
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/glyph.dart';
import '../../ui/icon.dart';
import '../../ui/markdown.dart';
import '../../ui/press_fill.dart';
import '../../ui/pull_up.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';
import 'inspector_parts.dart' show InspIconButton;

class DispatchDock extends StatefulWidget {
  const DispatchDock({
    super.key,
    required this.space,
    required this.origin,
    required this.onOpen,
    required this.onChanges,
    required this.onReview,
    required this.onMerge,
    this.prefs,
    this.feed,
    this.subagentTracker,
    this.onOpenSubagent,
    this.visible = true,
    this.pet,
    this.defaultTasksOpen,
    this.defaultSubagentsOpen,
  });

  /// 派出去的會話跟派它的在同一台。
  final ServerSpace space;

  /// 這台裝置的偏好：審查的意見放進「改动」的評論、處理到哪裡都存在這裡。
  final Prefs? prefs;

  /// 從這個會話派出去的。
  final String origin;

  /// 本會話的對話資料來源（與右側欄「子代理」分頁同一份）；提供時一併列出正在運行與剛完成的子代理。
  final TranscriptSource? feed;

  /// 由父層共用時傳入的子代理保留狀態追蹤器（省略時由小卡自行維護）。
  final DockSubagentsTracker? subagentTracker;

  /// 切到那個會話。
  final ValueChanged<String> onOpen;

  /// 「看改动」（任務）、「看意见」（被審查的會話）：切到那個會話，直接看它的「改动」。
  final ValueChanged<String> onChanges;

  /// 「审查」：請另一個 CLI 唯讀地審查這些改動。
  final ValueChanged<String> onReview;

  /// 「合并…」：worktree 的合併畫面。
  final ValueChanged<String> onMerge;

  /// 點擊子代理列時打開它的「查看过程」。
  final ValueChanged<Subagent>? onOpenSubagent;

  /// 會話目前是否在畫面上可見：不可見時暫停每秒計時與子代理紀錄查詢，切回可見時立即恢復。
  final bool visible;

  /// 像素寵物蹲在子代理小卡上緣時跟著的位置（右上角）；不蹲時是 null。
  final LayerLink? pet;

  /// 覆寫「派出去的任务／顺便问」預設展開狀態（未指定時手機預設收合、電腦預設展開）。
  final bool? defaultTasksOpen;

  /// 覆寫子代理分組的展開狀態（例如從 WorkDock 點擊「子代理 n」徽章時直接同步展開）。
  final bool? defaultSubagentsOpen;

  @override
  State<DispatchDock> createState() => _DispatchDockState();
}

class _DispatchDockState extends State<DispatchDock> {
  // 派出去的任務／順便問在手機寬度預設收合、電腦寬度預設展開；子代理分組在雙端一律預設折疊。
  bool? _tasksOpen;
  var _subagentsOpen = false;
  var _lastKeyboard = 0.0;
  Timer? _tick;
  Timer? _subagentTick;
  Timer? _expiryTimer;
  DockSubagentsTracker? _ownTracker;

  /// 每 5 秒加一：狀態的字重算、在做的任務重讀改動。
  var _beat = 0;

  ReviewMarks get _marks => ReviewMarks.of(widget.prefs);

  DockSubagentsTracker get _tracker => widget.subagentTracker ?? (_ownTracker ??= DockSubagentsTracker());

  @override
  void initState() {
    super.initState();
    if (widget.defaultSubagentsOpen == true) _subagentsOpen = true;
    widget.space.addListener(_changed);
    widget.feed?.addListener(_changed);
    ReviewOutcomes.instance.addListener(_changed);
    _marks.addListener(_changed);
    _tick = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted && _tasks.isNotEmpty) setState(() => _beat += 1);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    if (keyboard > 0 && _lastKeyboard == 0 && UiScale.mobileOf(context)) {
      _tasksOpen = false;
      _subagentsOpen = false;
    }
    _lastKeyboard = keyboard;
  }

  @override
  void didUpdateWidget(DispatchDock old) {
    super.didUpdateWidget(old);
    if (old.space != widget.space) {
      old.space.removeListener(_changed);
      widget.space.addListener(_changed);
    }
    if (old.feed != widget.feed) {
      old.feed?.removeListener(_changed);
      widget.feed?.addListener(_changed);
    }
    if (old.origin != widget.origin) {
      _ownTracker?.reset();
      _tasksOpen = null;
      _subagentsOpen = widget.defaultSubagentsOpen == true;
    } else if (widget.defaultSubagentsOpen == true && old.defaultSubagentsOpen != true) {
      _tasksOpen = true;
      _subagentsOpen = true;
    }
    if (old.prefs != widget.prefs) {
      ReviewMarks.of(old.prefs).removeListener(_changed);
      _marks.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.space.removeListener(_changed);
    widget.feed?.removeListener(_changed);
    ReviewOutcomes.instance.removeListener(_changed);
    _marks.removeListener(_changed);
    _tick?.cancel();
    _subagentTick?.cancel();
    _expiryTimer?.cancel();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// 依目前子代理的運行與保留狀態排定計時器：僅在可見、子代理分組展開且有運行中子代理時每秒重算已運行時間；
  /// 有剛完成的子代理時，不論折疊與否皆在到期時觸發自動移除。
  void _syncSubagentTimers(List<Subagent> subagents, int now, {required bool subagentsExpanded}) {
    final hasRunning =
        widget.visible && subagentsExpanded && subagents.any((agent) => agent.state == SubagentState.running);
    if (hasRunning && _subagentTick == null) {
      _subagentTick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!hasRunning && _subagentTick != null) {
      _subagentTick?.cancel();
      _subagentTick = null;
    }
    _expiryTimer?.cancel();
    _expiryTimer = null;
    final expiry = _tracker.nextExpiry(now);
    if (expiry != null) {
      _expiryTimer = Timer(expiry + const Duration(milliseconds: 50), () {
        if (mounted) setState(() {});
      });
    }
  }

  List<Session> get _tasks => dispatchedFrom(widget.space.sessions, widget.origin, widget.origin);

  /// 收起做完了的：隱藏那個會話（CLI 還開著的一起結束）。
  Future<void> _hide(Session session) async {
    try {
      await widget.space.api.post<Object?>('/sessions/batch', {
        'action': 'hide',
        'ids': [session.id],
      });
      widget.space.settle('hide', {session.id}, clock.now().millisecondsSinceEpoch);
    } on ApiError {
      // 沒收起來：那一列留著，可以再按一次。
    }
  }

  /// 審查做到哪裡、結論是什麼（網頁端的 useVerdict）：做完了讀它寫的意見，第一次讀到時放進被審查的會話的評論。
  _Verdict? _verdictOf(Session? review, int now) {
    if (review == null) return null;
    final space = widget.space;
    final outcome = ReviewOutcomes.instance.of(space, review);
    final target = review.reviewOf == null ? null : (latestOf(space.sessions, review.reviewOf!)?.id ?? review.reviewOf);
    if (outcome != null && !outcome.loading && !outcome.failed && target != null && _marks.markOf(review.id) == null) {
      // 畫完再放（放進評論會通知改動面板）。
      WidgetsBinding.instance.addPostFrameCallback((_) => _marks.apply(review, outcome.findings, target, space.agents));
    }
    final verdict = verdictOf(
      review,
      working: taskStatus(review, now),
      outcome: outcome,
      mark: _marks.markOf(review.id),
    );
    if (verdict == null) return null;
    return (
      review: review,
      tone: verdict.tone,
      text: verdict.text,
      count: verdict.count,
      fix: verdict.fix ? () => _fix(review, outcome!.findings) : null,
    );
  }

  /// 「交给它修」：把意見交回被審查的會話（現在是哪一個照接替的找），記下來、評論裡這次的意見拿掉。
  Future<void> _fix(Session review, List<Finding> findings) async {
    final space = widget.space;
    final target = latestOf(space.sessions, review.reviewOf!);
    if (target == null) throw const _FixError('被审查的会话不在了');
    try {
      await space.api.post<Object?>('/sessions/${Uri.encodeComponent(target.id)}/queue', {
        'text': fixPrompt(findings, review.agent, scopeOf(target)),
      });
    } on ApiError catch (failure) {
      if (failure.code == 'input_control_required') {
        if (target.id == widget.origin) {
          throw const _FixError('该会话当前由其他设备控制，请先点击「切换到这台」后再试');
        }
        final title = taskTitle(target);
        final label = title.isEmpty ? '被审查的会话' : '「$title」';
        throw _FixError('$label当前由其他设备控制，请先打开该会话并切换输入权后再试');
      }
      throw _FixError(failure.message);
    }
    _marks.sent(review, target.id, space.agents);
  }

  /// 審查那一列的「看意见」：被審查的會話現在是哪一個（不是審查、或那個會話不在清單裡時是 null）。
  VoidCallback? _findingsOf(Session session) {
    final reviewed = session.reviewOf;
    if (reviewed == null || session.aside) return null;
    final target = latestOf(widget.space.sessions, reviewed);
    return target == null ? null : () => widget.onChanges(target.id);
  }

  @override
  Widget build(BuildContext context) {
    final now = clock.now().millisecondsSinceEpoch;
    final tasks = _tasks;
    final feed = widget.feed;
    final subagents = feed == null ? const <Subagent>[] : _tracker.sync(feed.subagents, now);
    if (subagents.isEmpty && _subagentsOpen) {
      _subagentsOpen = false;
    }
    final hasSubagents = subagents.isNotEmpty;
    final mixed = tasks.isNotEmpty && hasSubagents;
    final tasksOpen = _tasksOpen ?? (widget.defaultTasksOpen ?? !UiScale.mobileOf(context));
    final headerExpanded = tasks.isEmpty ? _subagentsOpen : tasksOpen;
    final subagentsExpanded = hasSubagents && (tasks.isEmpty ? _subagentsOpen : (tasksOpen && _subagentsOpen));
    _syncSubagentTimers(subagents, now, subagentsExpanded: subagentsExpanded);
    if (tasks.isEmpty && subagents.isEmpty) return const SizedBox.shrink();
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final busy = tasks.where(taskWorking).length;
    final asides = tasks.where((session) => session.aside).length;
    final taskCount = tasks.length - asides;
    final busyAsides = tasks.where((session) => session.aside && taskWorking(session)).length;
    final busyOnlyTasks = busy - busyAsides;
    final runningSubagents = subagents.where((agent) => agent.state == SubagentState.running).length;
    final label = dockLabel(
      taskCount,
      asides,
      subagents: subagents.length,
      busyTasks: busyOnlyTasks,
      busyAsides: busyAsides,
      runningSubagents: runningSubagents,
    );
    final busyLabel = dockBusyLabel(busyTasks: busy, runningSubagents: runningSubagents, mixed: mixed);
    final headerIcon = tasks.isEmpty
        ? TapIcon.bot
        : asides == tasks.length && subagents.isEmpty
        ? TapIcon.messageCircleQuestion
        : TapIcon.forward;
    final semanticsLabel = busyLabel.isEmpty
        ? label
        : hasSubagents
        ? '$label · $busyLabel'
        : '$label $busyLabel';
    final subagentGroupTitle = '子代理 ${subagents.length} 个';
    final subagentGroupBusy = runningSubagents > 0 ? '$runningSubagents 个在运行' : '';
    final subagentGroupSemantics = subagentGroupBusy.isEmpty
        ? subagentGroupTitle
        : '$subagentGroupTitle · $subagentGroupBusy';
    void toggleHeader() {
      setState(() {
        if (tasks.isEmpty) {
          _subagentsOpen = !_subagentsOpen;
        } else {
          _tasksOpen = !tasksOpen;
        }
      });
    }

    void toggleSubagents() => setState(() => _subagentsOpen = !_subagentsOpen);
    final text = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    final media = MediaQuery.of(context);
    final availHeight = math.max(0.0, media.size.height - media.viewInsets.bottom - media.viewPadding.top);
    // 僅展開子代理清單時限高在 300u 以內；含多筆派工／順便問列時讓出足夠可視高度，避免底部操作鈕被截出視口。
    final maxListHeight = tasks.isEmpty
        ? math.max(96.0, math.min(availHeight * 0.36, 300 * k))
        : math.max(96.0, availHeight * (media.viewInsets.bottom > 0 ? 0.45 : 0.72));
    Widget card = Container(
      decoration: BoxDecoration(
        color: theme.dark ? c.surface : c.bg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: DefaultTextStyle.merge(
        style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            FocusTap(
              onTap: toggleHeader,
              child: Semantics(
                button: true,
                container: true,
                expanded: headerExpanded,
                label: semanticsLabel,
                onTap: toggleHeader,
                excludeSemantics: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: toggleHeader,
                  child: Container(
                    constraints: BoxConstraints(minHeight: 32 * 13 / 14),
                    padding: EdgeInsets.only(left: 12 * k, right: 10 * k),
                    child: Row(
                      spacing: 8 * k,
                      children: [
                        TapIconView(headerIcon, size: 14 * k, color: c.brand),
                        // 標題與運行摘要先拿夠寬度，箭頭靠右（Flexible 加 Spacer 會各分一半，標題被截掉）。
                        Expanded(
                          child: Row(
                            spacing: hasSubagents ? 4 * k : 8 * k,
                            children: [
                              Flexible(
                                child: Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: text.copyWith(fontWeight: tapWeight(FontWeight.w600)),
                                ),
                              ),
                              if (busyLabel.isNotEmpty)
                                Text(
                                  hasSubagents ? '· $busyLabel' : busyLabel,
                                  maxLines: 1,
                                  style: text.copyWith(color: c.brand),
                                ),
                            ],
                          ),
                        ),
                        AnimatedRotation(
                          turns: headerExpanded ? 0 : -0.25,
                          duration: TapMotion.fast,
                          child: TapIconView(TapIcon.chevronDown, size: 14 * k, color: c.mutedFg),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (headerExpanded)
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxListHeight),
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(4 * k, 0, 4 * k, 4 * k),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final session in tasks)
                        Container(
                          key: ValueKey(session.id),
                          decoration: BoxDecoration(
                            border: Border(
                              top: BorderSide(color: c.border, width: k),
                            ),
                          ),
                          child: _Row(
                            space: widget.space,
                            session: session,
                            now: now,
                            beat: _beat,
                            // 審查那一列是它自己；任務是它最近的一次審查（寫在第三行）。
                            verdict: session.aside
                                ? null
                                : _verdictOf(
                                    session.reviewOf != null
                                        ? session
                                        : latestReview(widget.space.sessions, session.id),
                                    now,
                                  ),
                            onOpen: () => widget.onOpen(session.id),
                            onChanges: () => widget.onChanges(session.id),
                            // 審查那一列的「看意见」：被審查的會話現在是哪一個（不在清單裡時沒有這顆）。
                            onFindings: _findingsOf(session),
                            onReview: () => widget.onReview(session.id),
                            onMerge: () => widget.onMerge(session.id),
                            onHide: () => unawaited(_hide(session)),
                          ),
                        ),
                      if (mixed)
                        Container(
                          key: const ValueKey('dock-subagents-group'),
                          decoration: BoxDecoration(
                            border: Border(
                              top: BorderSide(color: c.border, width: k),
                            ),
                          ),
                          child: FocusTap(
                            onTap: toggleSubagents,
                            child: Semantics(
                              button: true,
                              container: true,
                              expanded: _subagentsOpen,
                              label: subagentGroupSemantics,
                              onTap: toggleSubagents,
                              excludeSemantics: true,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: toggleSubagents,
                                child: Container(
                                  constraints: BoxConstraints(minHeight: touch ? 36 * k : 30 * 13 / 14),
                                  padding: EdgeInsets.symmetric(horizontal: 8 * k),
                                  child: Row(
                                    spacing: 6 * k,
                                    children: [
                                      TapIconView(TapIcon.bot, size: 13 * k, color: c.brand),
                                      Expanded(
                                        child: Row(
                                          spacing: 4 * k,
                                          children: [
                                            Flexible(
                                              child: Text(
                                                subagentGroupTitle,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: text.copyWith(fontWeight: tapWeight(FontWeight.w600)),
                                              ),
                                            ),
                                            if (subagentGroupBusy.isNotEmpty)
                                              Text(
                                                '· $subagentGroupBusy',
                                                maxLines: 1,
                                                style: text.copyWith(color: c.brand),
                                              ),
                                          ],
                                        ),
                                      ),
                                      AnimatedRotation(
                                        turns: _subagentsOpen ? 0 : -0.25,
                                        duration: TapMotion.fast,
                                        child: TapIconView(TapIcon.chevronDown, size: 13 * k, color: c.mutedFg),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (subagentsExpanded)
                        for (final agent in subagents)
                          Container(
                            key: ValueKey('subagent:${agent.id}'),
                            decoration: BoxDecoration(
                              border: Border(
                                top: BorderSide(color: c.border, width: k),
                              ),
                            ),
                            child: _SubagentRow(
                              space: widget.space,
                              origin: widget.origin,
                              agent: agent,
                              now: now,
                              visible: widget.visible,
                              onOpen: widget.onOpenSubagent == null ? null : () => widget.onOpenSubagent!(agent),
                            ),
                          ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
    if (widget.pet case final link?) {
      card = Stack(
        clipBehavior: Clip.none,
        children: [
          card,
          Positioned(
            top: 0,
            right: 0,
            child: CompositedTransformTarget(link: link, child: const SizedBox.shrink()),
          ),
        ],
      );
    }
    return Padding(
      padding: EdgeInsets.only(bottom: 8 * k),
      child: card,
    );
  }
}

/// 送不出去的原因（寫在「再交一次」的說明裡）。
class _FixError implements Exception {
  const _FixError(this.message);

  final String message;
}

/// 一次審查做到哪裡：審查的會話、第二行（或任務的第三行）寫什麼、幾條意見；[fix] 是「交给它修」（沒有可交的時是 null）。
typedef _Verdict = ({Session review, RowTone tone, String text, int count, Future<void> Function()? fix});

/// 一列：任務、順便問或交叉審查。
class _Row extends StatefulWidget {
  const _Row({
    required this.space,
    required this.session,
    required this.now,
    required this.beat,
    required this.verdict,
    required this.onOpen,
    required this.onChanges,
    required this.onFindings,
    required this.onReview,
    required this.onMerge,
    required this.onHide,
  });

  final ServerSpace space;
  final Session session;
  final int now;
  final int beat;

  /// 審查那一列：它自己的結論；任務：最近的一次審查（沒有是 null）。
  final _Verdict? verdict;
  final VoidCallback onOpen;
  final VoidCallback onChanges;

  /// 「看意见」：被審查的會話的「改动」（找不到那個會話時是 null）。
  final VoidCallback? onFindings;
  final VoidCallback onReview;
  final VoidCallback onMerge;
  final VoidCallback onHide;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  /// 在自己的 worktree 裡改了什麼（任務）。
  BranchChanges? _changes;

  /// 順便問的回答。
  String? _answer;

  /// 上一次讀的時候會話的樣子：變了（開始做、做完了、結束了）就重新讀。
  String _stage = '';
  var _beat = -1;
  var _reading = false;
  var _fixError = '';

  Session get _session => widget.session;

  String get _path => '/sessions/${Uri.encodeComponent(_session.id)}';

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(_Row old) {
    super.didUpdateWidget(old);
    _refresh();
  }

  void _refresh() {
    final session = _session;
    final cli = session.cli;
    final stage = '${session.status}:${cli?.state ?? ''}:${cli?.since ?? ''}';
    final changed = stage != _stage;
    _stage = stage;
    if (session.aside) {
      // 做完了才讀回答；又問了一次、做完了再讀新的。
      if (changed) {
        _answer = null;
        if (!taskWorking(session)) unawaited(_readAnswer(stage));
      }
      return;
    }
    if (session.reviewOf != null || liveWorktree(session) == null) return;
    // CLI 在工作時每 5 秒重讀。
    final state = cli?.state;
    final working = session.status == 'running' && (state == 'busy' || state == 'background');
    if (changed || (working && widget.beat != _beat)) unawaited(_readChanges());
    _beat = widget.beat;
  }

  Future<void> _readChanges() async {
    if (_reading) return;
    _reading = true;
    try {
      final json = await widget.space.api.get<Map<String, dynamic>>('$_path/worktree/changes');
      if (mounted) setState(() => _changes = BranchChanges.fromJson(json));
    } on ApiError {
      // 讀不到：不寫改了什麼。
    } finally {
      _reading = false;
    }
  }

  Future<void> _readAnswer(String stage) async {
    try {
      final page = await widget.space.api.get<Map<String, dynamic>>('$_path/transcript');
      final events = page['events'];
      if (mounted && stage == _stage) setState(() => _answer = answerText(events is List ? events : const []).trim());
    } on ApiError {
      // 讀不到：只寫狀態。
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final session = _session;
    final done = !taskWorking(session);
    final status = taskStatus(session, widget.now);
    final review = session.reviewOf != null && !session.aside;
    final title = review ? '${agentNameOf(session.agent, widget.space.agents)} 审查' : taskTitle(session);
    final worktree = session.aside || review ? null : liveWorktree(session);
    final changes = _changes;
    final totals = worktree != null && changes != null ? changeTotals(changes) : null;
    final changed = totals != null && totals.files > 0;
    final answer = session.aside && done ? (_answer ?? '') : '';
    final verdict = widget.verdict;
    final small = TapText.sans(11.1429, height: 16.7143);
    Color toneColor(RowTone tone) => switch (tone) {
      RowTone.busy => c.brand,
      RowTone.attention => mix(c.warning, 0.75, c.fg),
      RowTone.done => c.fg2,
      RowTone.idle => c.mutedFg,
    };
    // 任務最近的一次交叉審查（`.dispatch-review`）：有意見時是警告色，在做時品牌色，其餘淡灰。
    Color reviewColor(RowTone tone) => switch (tone) {
      RowTone.attention || RowTone.busy => toneColor(tone),
      _ => c.mutedFg,
    };
    final second = answer.isNotEmpty
        ? Text('回答了', maxLines: 1, style: small.copyWith(color: c.fg2))
        : review
        // 審查那一列：做完了寫結論（幾條意見），還在做照會話的狀態。
        ? Text(
            verdict?.text ?? status.text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: small.copyWith(color: toneColor(verdict?.tone ?? status.tone)),
          )
        : Text.rich(
            TextSpan(
              text: status.text,
              children: [
                if (changed) ...[
                  TextSpan(text: ' · ${totals.files}${changes!.truncated ? '+' : ''} 个文件'),
                  if (totals.added > 0)
                    TextSpan(
                      text: ' +${totals.added}',
                      style: TextStyle(color: c.success, fontWeight: tapWeight(FontWeight.w500)),
                    ),
                  if (totals.removed > 0)
                    TextSpan(
                      text: ' −${totals.removed}',
                      style: TextStyle(color: c.destructive, fontWeight: tapWeight(FontWeight.w500)),
                    ),
                ],
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: small.copyWith(color: toneColor(status.tone)),
          );
    final main = Semantics(
      button: true,
      container: true,
      label: title,
      hint: session.aside ? '打开，接着问' : '打开',
      onTap: widget.onOpen,
      excludeSemantics: true,
      child: _Hover(
        onTap: widget.onOpen,
        child: Padding(
          padding: EdgeInsets.fromLTRB(8 * k, 8 * k, 6 * k, 8 * k),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10 * k,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: SizedBox(
                  width: 16 * k,
                  height: 16 * k,
                  child: Stack(
                    clipBehavior: Clip.none,
                    alignment: Alignment.center,
                    children: [
                      AgentIcon(session.agent, size: 14 * k),
                      Positioned(
                        right: -3 * k,
                        bottom: -2 * k,
                        child: Container(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(color: TapTheme.of(context).dark ? c.surface : c.bg, spreadRadius: 2 * k),
                            ],
                          ),
                          child: StateGlyph(GlyphState.values.byName(sessionState(session, widget.now).name)),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: k,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg),
                    ),
                    second,
                    if (!review && !session.aside && verdict != null)
                      Row(
                        spacing: 4 * k,
                        children: [
                          TapIconView(TapIcon.scanSearch, size: 12 * k, color: reviewColor(verdict.tone)),
                          Flexible(
                            child: Text(
                              '${reviewLabel(verdict.review, widget.space.agents)}：${verdict.text}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: small.copyWith(color: reviewColor(verdict.tone)),
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final actions = <Widget>[
      if (session.aside) ...[
        if (done) _Action(label: '接着问', onPressed: widget.onOpen),
      ] else if (!review) ...[
        if (changed) _Action(label: '看改动', onPressed: widget.onChanges),
        if (verdict?.fix != null)
          _FixButton(fix: verdict!.fix!, onError: (msg) => setState(() => _fixError = msg))
        // 最近的一次審查還在做時不再給「审查」。
        else if (done && changed && !(verdict != null && !reviewDone(verdict.review)))
          _Action(label: '审查', icon: TapIcon.scanSearch, onPressed: widget.onReview),
        if (worktree != null && done && changed)
          _Action(label: '合并…', icon: TapIcon.gitMerge, onPressed: widget.onMerge),
      ] else ...[
        if (reviewDone(session) && (verdict?.count ?? 0) > 0 && widget.onFindings != null)
          _Action(label: '看意见', onPressed: widget.onFindings!),
        if (verdict?.fix != null) _FixButton(fix: verdict!.fix!, onError: (msg) => setState(() => _fixError = msg)),
      ],
      if (done) _HideButton(running: session.status == 'running', title: title, onHide: widget.onHide),
    ];
    final errorLine = _fixError.isEmpty
        ? null
        : Padding(
            padding: EdgeInsets.fromLTRB(34 * k, 0, 8 * k, 6 * k),
            child: Semantics(
              liveRegion: true,
              child: Text(_fixError, style: TapText.sans(10.6786, height: 15.5, color: c.destructive)),
            ),
          );
    final answerBox = answer.isEmpty
        ? null
        : Container(
            margin: EdgeInsets.fromLTRB(34 * k, 0, 8 * k, 8 * k),
            constraints: BoxConstraints(maxHeight: math.min(MediaQuery.sizeOf(context).height * 0.36, 300 * k)),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
            child: SingleChildScrollView(
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
              child: MarkdownView(answer, fontSize: 12.0714, lineHeight: 1.6, color: c.fg),
            ),
          );
    // 窄的（手機）動作放到下一行，標題與狀態先寫完整；寬的排在同一列。
    final narrow = MediaQuery.sizeOf(context).width <= 520;
    final bar = actions.isEmpty
        ? null
        : Padding(
            padding: EdgeInsets.symmetric(horizontal: 4 * k),
            child: Row(mainAxisSize: MainAxisSize.min, spacing: 2 * k, children: actions),
          );
    if (narrow) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          main,
          ?answerBox,
          if (bar != null)
            PullUp(
              by: answerBox == null ? 4 * k : 0,
              child: Align(alignment: Alignment.centerRight, child: bar),
            ),
          ?errorLine,
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          spacing: 6 * k,
          children: [
            Expanded(child: main),
            ?bar,
          ],
        ),
        ?errorLine,
        ?answerBox,
      ],
    );
  }
}

/// 點了切過去的那一塊（`.dispatch-main`）：圓角 8，滑鼠移上去底色 --muted。
class _Hover extends StatefulWidget {
  const _Hover({required this.onTap, required this.child});

  final VoidCallback onTap;
  final Widget child;

  @override
  State<_Hover> createState() => _HoverState();
}

class _HoverState extends State<_Hover> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: _hover && !UiScale.touchOf(context) ? c.muted : null,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          ),
          child: widget.child,
        ),
      ),
    );
  }
}

/// 一顆動作（`.dispatch-actions .text-button`）：品牌色的字，左右 6；觸控時 36 高、滑鼠 30。[danger] 是紅字；[primary] 是
/// 「交给它修」（品牌色薄染底、粗一點）。
class _Action extends StatelessWidget {
  const _Action({
    required this.label,
    this.icon,
    required this.onPressed,
    this.danger = false,
    this.enabled = true,
    this.primary = false,
    this.spin = false,
    this.hint,
  });

  final String label;
  final TapIcon? icon;
  final VoidCallback onPressed;
  final bool danger;
  final bool enabled;
  final bool primary;

  /// 圖示換成轉圈（送出中）。
  final bool spin;

  /// 無障礙說明（網頁端的 title）。
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = danger ? c.destructive : c.brand;
    return Semantics(
      button: true,
      container: true,
      enabled: enabled,
      label: label,
      hint: hint,
      onTap: enabled ? onPressed : null,
      excludeSemantics: true,
      // 按著時品牌色薄染的底（`.text-button:active`）；「交给它修」本來就是這個底（`.dispatch-actions .text-button.is-primary`
      // 蓋過按住的那條），按著不變。
      child: PressFill(
        onTap: enabled ? onPressed : null,
        fill: primary ? const Color(0x00000000) : null,
        child: AnimatedOpacity(
          duration: TapMotion.normal,
          // 停用時：一般的淡到 0.4；「交给它修」送出中 0.6（`.dispatch-actions .text-button:disabled`）。
          opacity: enabled ? 1 : (primary ? 0.6 : 0.4),
          child: Container(
            height: UiScale.touchOf(context) ? 36 : 30 * k,
            padding: EdgeInsets.symmetric(horizontal: 6 * k),
            decoration: primary
                ? BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k))
                : null,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4 * k,
              children: [
                if (spin)
                  Spinner(size: 13 * k, color: color)
                else if (icon != null)
                  TapIconView(icon!, size: 13 * k, color: color),
                Text(
                  label,
                  maxLines: 1,
                  style: TapText.sans(
                    11.6071,
                    height: 17.4107,
                    weight: primary ? FontWeight.w600 : FontWeight.w500,
                    color: color,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 「交给它修」：送出去之前按鈕轉圈，送不出去將原因直接顯示在列下並將按鈕改為「再交一次」。
class _FixButton extends StatefulWidget {
  const _FixButton({required this.fix, this.onError});

  final Future<void> Function() fix;
  final ValueChanged<String>? onError;

  @override
  State<_FixButton> createState() => _FixButtonState();
}

class _FixButtonState extends State<_FixButton> {
  var _busy = false;
  var _error = '';

  Future<void> _press() async {
    setState(() {
      _busy = true;
      _error = '';
    });
    widget.onError?.call('');
    try {
      await widget.fix();
    } on _FixError catch (failure) {
      if (mounted) {
        final msg = '发送失败：${failure.message}';
        setState(() => _error = msg);
        widget.onError?.call(msg);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => _Action(
    label: _error.isNotEmpty ? '再交一次' : '交给它修',
    icon: TapIcon.wrench,
    primary: true,
    spin: _busy,
    enabled: !_busy,
    hint: _error.isNotEmpty ? _error : '将审查意见交回会话并要求按意见修复',
    onPressed: () => unawaited(_press()),
  );
}

/// 收起的按鈕：CLI 還開著（做完了在等下一句）的先確認，並排「取消」且 5 秒無操作自動復位（確認鍵出現後 0.6 秒內按不下）。
class _HideButton extends StatefulWidget {
  const _HideButton({required this.running, required this.title, required this.onHide});

  final bool running;
  final String title;
  final VoidCallback onHide;

  @override
  State<_HideButton> createState() => _HideButtonState();
}

class _HideButtonState extends State<_HideButton> {
  var _confirming = false;
  var _armed = false;
  Timer? _timer;
  Timer? _resetTimer;

  @override
  void dispose() {
    _timer?.cancel();
    _resetTimer?.cancel();
    super.dispose();
  }

  void _cancel() {
    _timer?.cancel();
    _resetTimer?.cancel();
    setState(() {
      _confirming = false;
      _armed = false;
    });
  }

  void _ask() {
    if (!widget.running) return widget.onHide();
    _timer?.cancel();
    _resetTimer?.cancel();
    setState(() {
      _confirming = true;
      _armed = false;
    });
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armed = true);
    });
    _resetTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) {
        setState(() {
          _confirming = false;
          _armed = false;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    if (_confirming) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 2 * k,
        children: [
          _Action(label: '取消', onPressed: _cancel),
          _Action(
            label: '结束并收起',
            danger: true,
            enabled: _armed,
            onPressed: () {
              _timer?.cancel();
              _resetTimer?.cancel();
              widget.onHide();
            },
          ),
        ],
      );
    }
    // `.icon-button.is-small`：26 寬（觸控時 36 高，`.dispatch-actions .icon-button`）、14 的叉；按著時 --muted 的底、
    // --fg 的叉（`.icon-button:active`），以前按著不變色。
    return InspIconButton(
      icon: TapIcon.x,
      label: '收起「${widget.title}」',
      hint: '隐藏这个会话，可以在「已隐藏」里找回',
      small: true,
      size: 14,
      width: 26,
      height: UiScale.touchOf(context) ? 36 : 26,
      onTap: _ask,
    );
  }
}

/// 依子代理類型挑選圖示（Explore、Plan、審查、測試、終端等各有辨識圖示，預設為機器人圖示）。
TapIcon subagentTypeIcon(String agentType) {
  final lower = agentType.trim().toLowerCase();
  if (lower == 'explore' || lower.contains('research')) return TapIcon.search;
  if (lower == 'plan' || lower.contains('plan')) return TapIcon.listTodo;
  if (lower.contains('review')) return TapIcon.scanSearch;
  if (lower.contains('test') || lower == 'qa' || lower.contains('verify')) return TapIcon.flaskConical;
  if (lower == 'bash' || lower.contains('shell')) return TapIcon.squareTerminal;
  return TapIcon.bot;
}

/// 輸入卡上方小卡裡的一列子代理：類型圖示帶狀態點、說明、第二行正在做的事與已運行多久；整列點擊打開「查看过程」。
class _SubagentRow extends StatefulWidget {
  const _SubagentRow({
    required this.space,
    required this.origin,
    required this.agent,
    required this.now,
    required this.visible,
    this.onOpen,
  });

  final ServerSpace space;
  final String origin;
  final Subagent agent;
  final int now;
  final bool visible;
  final VoidCallback? onOpen;

  @override
  State<_SubagentRow> createState() => _SubagentRowState();
}

class _SubagentRowState extends State<_SubagentRow> {
  static const _minFetchInterval = Duration(seconds: 5);

  String? _activity;
  String _stamp = '';
  var _reading = false;
  var _stale = false;
  var _deferredByHidden = false;
  DateTime? _lastFetchAt;
  Timer? _throttleTimer;

  @override
  void initState() {
    super.initState();
    _maybeReadActivity();
  }

  @override
  void didUpdateWidget(_SubagentRow old) {
    super.didUpdateWidget(old);
    if (old.origin != widget.origin || old.agent.id != widget.agent.id) {
      _activity = null;
      _stamp = '';
      _deferredByHidden = false;
      _lastFetchAt = null;
      _throttleTimer?.cancel();
      _throttleTimer = null;
    }
    if (!widget.visible) {
      if (_throttleTimer != null) {
        _throttleTimer?.cancel();
        _throttleTimer = null;
        _deferredByHidden = true;
      }
      return;
    }
    if (_deferredByHidden) {
      _deferredByHidden = false;
      _stamp = '';
    }
    _maybeReadActivity();
  }

  @override
  void dispose() {
    _throttleTimer?.cancel();
    super.dispose();
  }

  /// 子代理仍在運行且工具數改變時，以節流單次 GET 讀取最新一步活動（忽略僅 `updatedAt` 變動，每列最短間隔 5 秒，
  /// 且在會話不可見時不發送請求）。
  void _maybeReadActivity() {
    if (!widget.visible) return;
    final agent = widget.agent;
    if (agent.state != SubagentState.running) return;
    final stamp = '${widget.origin}:${agent.id}:${agent.tools}';
    if (stamp == _stamp) return;
    _stamp = stamp;
    if (_reading) {
      _stale = true;
      return;
    }
    final last = _lastFetchAt;
    if (last != null) {
      final elapsed = clock.now().difference(last);
      if (elapsed < _minFetchInterval) {
        _throttleTimer?.cancel();
        _throttleTimer = Timer(_minFetchInterval - elapsed, () {
          _throttleTimer = null;
          if (!mounted || !widget.visible || widget.agent.state != SubagentState.running) return;
          if (_reading) {
            _stale = true;
            return;
          }
          unawaited(_readActivity(_stamp));
        });
        return;
      }
    }
    _throttleTimer?.cancel();
    _throttleTimer = null;
    unawaited(_readActivity(stamp));
  }

  Future<void> _readActivity(String stamp) async {
    _reading = true;
    _stale = false;
    _lastFetchAt = clock.now();
    final origin = widget.origin;
    final id = widget.agent.id;
    try {
      final path = '/sessions/${Uri.encodeComponent(origin)}/subagents/${Uri.encodeComponent(id)}/transcript';
      final page = await widget.space.api.get<Map<String, dynamic>>(path);
      final events = page['events'];
      final activity = events is List ? subagentActivityOf(events) : null;
      if (mounted && widget.origin == origin && widget.agent.id == id && activity != _activity) {
        setState(() => _activity = activity);
      }
    } catch (_) {
      // 讀不到或測試未模擬子代理紀錄時，靜默退回顯示工具次數與已運行時間。
    } finally {
      _reading = false;
      if (mounted && _stale && widget.agent.state == SubagentState.running) {
        final next = _stamp;
        if (next != stamp) {
          if (!widget.visible) {
            _deferredByHidden = true;
          } else {
            final elapsed = _lastFetchAt == null ? _minFetchInterval : clock.now().difference(_lastFetchAt!);
            if (elapsed >= _minFetchInterval) {
              unawaited(_readActivity(next));
            } else {
              _throttleTimer?.cancel();
              _throttleTimer = Timer(_minFetchInterval - elapsed, () {
                _throttleTimer = null;
                if (!mounted || !widget.visible || widget.agent.state != SubagentState.running || _reading) return;
                unawaited(_readActivity(_stamp));
              });
            }
          }
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final agent = widget.agent;
    final running = agent.state == SubagentState.running;
    final done = agent.state == SubagentState.done;
    final title = subagentDockTitle(agent);
    final subtitle = subagentDockSubtitle(agent, activity: _activity, now: widget.now);
    final secondColor = running
        ? c.brand
        : done
        ? c.fg2
        : c.mutedFg;
    final badge = switch (agent.state) {
      SubagentState.running => const StateGlyph(GlyphState.flowing),
      SubagentState.done => Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(color: c.success, shape: BoxShape.circle),
      ),
      SubagentState.stopped => const StateGlyph(GlyphState.interrupted),
    };
    final content = Padding(
      padding: EdgeInsets.fromLTRB(8 * k, 8 * k, 8 * k, 8 * k),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        spacing: 10 * k,
        children: [
          SizedBox(
            width: 16 * k,
            height: 16 * k,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.center,
              children: [
                TapIconView(subagentTypeIcon(agent.agentType), size: 14 * k, color: running ? c.brand : c.fg2),
                Positioned(
                  right: -3 * k,
                  bottom: -2 * k,
                  child: Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      boxShadow: [BoxShadow(color: theme.dark ? c.surface : c.bg, spreadRadius: 2 * k)],
                    ),
                    child: badge,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: k,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg),
                ),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.1429, height: 16.7143, color: secondColor),
                ),
              ],
            ),
          ),
          if (widget.onOpen != null) TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
        ],
      ),
    );
    final open = widget.onOpen;
    if (open == null) return content;
    return FocusTap(
      onTap: open,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        container: true,
        label: '$title，$subtitle',
        hint: '查看过程',
        onTap: open,
        excludeSemantics: true,
        child: _Hover(onTap: open, child: content),
      ),
    );
  }
}
