// 團隊檢查器的「验证」分頁與時間線上的驗證小卡。驗證佇列項目寫在專案
// 根目錄的 tap-code.json，同一份內容的結果共用；`/info` 的 capabilities.teamVerify 為 true 時才顯示。
// 上面列出驗證項目（每項一顆「运行」，可選照哪一位成員的工作目錄驗），下面是執行中、排隊中（第幾位）、最近的結果；點開一筆看
// 日誌最後 200 行（等寬字、可捲動、可複製），失敗的結果可以「重新运行」。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../logic/team.dart';
import '../../state/teams.dart';
import '../../theme/theme.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/toast.dart';
import '../../ui/ui_scale.dart';
import 'team_lead.dart' show TeamLeadScope;
import 'team_tap.dart';

/// 驗證狀態的顏色：通過綠、失敗紅、已中斷灰、執行中品牌色、排隊中提醒色。
Color verifyStatusColor(TapColors c, String status) => switch (status) {
  'passed' => c.success,
  'failed' => c.destructive,
  'running' => c.brand,
  'queued' => c.warning,
  _ => c.mutedFg,
};

bool _isVerifyBackground(AppLifecycleState? state) =>
    state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.detached;

/// 時間線上的一則驗證：一行小卡（項目名稱、狀態、用時），點了到「验证」分頁的那一筆。
/// 執行中時每秒照 `clock.now()` 即時遞增用時；不可見（`TickerMode` 停用）或 App 在背景時暫停計時器。
class TeamVerifyLine extends StatefulWidget {
  const TeamVerifyLine({super.key, required this.job, required this.onOpen});

  final TeamVerifyJob job;
  final ValueChanged<String> onOpen;

  @override
  State<TeamVerifyLine> createState() => _TeamVerifyLineState();
}

class _TeamVerifyLineState extends State<TeamVerifyLine> with WidgetsBindingObserver {
  Timer? _tick;
  var _tickerEnabled = true;
  var _inBackground = false;

  bool get _needsTick =>
      widget.job.status == 'running' && widget.job.startedAt != null && _tickerEnabled && !_inBackground;

  void _syncTick() {
    if (_needsTick && _tick == null) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted || !_needsTick) {
          _tick?.cancel();
          _tick = null;
          return;
        }
        setState(() {});
      });
    } else if (!_needsTick && _tick != null) {
      _tick!.cancel();
      _tick = null;
    }
  }

  @override
  void initState() {
    super.initState();
    _inBackground = _isVerifyBackground(WidgetsBinding.instance.lifecycleState);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    _syncTick();
  }

  @override
  void didUpdateWidget(covariant TeamVerifyLine old) {
    super.didUpdateWidget(old);
    if (old.job.status != widget.job.status || old.job.startedAt != widget.job.startedAt) {
      _syncTick();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextBg = _isVerifyBackground(state);
    if (nextBg == _inBackground) return;
    _inBackground = nextBg;
    _syncTick();
    if (!nextBg && _needsTick && mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final job = widget.job;
    final color = verifyStatusColor(c, job.status);
    final duration = switch (job.status) {
      'queued' => null,
      'running' when job.startedAt != null => verifyDurationText(
        math.max(0, clock.now().millisecondsSinceEpoch - job.startedAt!),
      ),
      _ => verifyDurationText(job.durationMs),
    };
    return Padding(
      padding: EdgeInsets.only(left: 40 * k),
      child: TeamTap(
        label: duration != null
            ? '验证「${job.name}」${verifyStatusLabel(job.status)}，用时 $duration，查看详情'
            : '验证「${job.name}」${verifyStatusLabel(job.status)}，查看详情',
        radius: TapSizes.radiusMd * k,
        onTap: () => widget.onOpen(job.jobId),
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border.all(color: mix(color, 0.35, c.border), width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          ),
          child: Row(
            spacing: 8 * k,
            children: [
              TapIconView(TapIcon.squareTerminal, size: 13, color: color),
              Expanded(
                child: Row(
                  spacing: 8 * k,
                  children: [
                    Flexible(
                      child: Text(
                        '验证「${job.name}」',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.8, height: 17.0, weight: FontWeight.w600, color: c.fg),
                      ),
                    ),
                    Text(
                      verifyStatusLabel(job.status),
                      style: TapText.sans(11.4, height: 17.0, weight: FontWeight.w600, color: color),
                    ),
                    if (duration != null) Text(duration, style: TapText.sans(11.0, height: 17.0, color: c.mutedFg)),
                  ],
                ),
              ),
              TapIconView(TapIcon.chevronRight, size: 13, color: c.mutedFg),
            ],
          ),
        ),
      ),
    );
  }
}

/// 檢查器的「验证」分頁。
class TeamVerifyPanel extends StatefulWidget {
  const TeamVerifyPanel({
    super.key,
    required this.controller,
    required this.summary,
    this.focusJobId,
    this.onPrefillLeader,
  });

  final TeamController controller;
  final TeamSummary summary;

  /// 從時間線點進來的那一筆：展開它的日誌並捲到看得見。
  final String? focusJobId;

  /// 驗證失敗／中斷時「发给统筹修复」回呼；未給時退回 [TeamLeadScope]。
  final ValueChanged<String>? onPrefillLeader;

  @override
  State<TeamVerifyPanel> createState() => _TeamVerifyPanelState();
}

class _TeamVerifyPanelState extends State<TeamVerifyPanel> {
  /// 展開了日誌的工作。
  String? _open;
  final _logs = <String, String>{};
  final _logErrors = <String, String>{};
  final _loadingLogs = <String>{};
  final _rerunning = <String>{};

  /// 展開了日誌的那一筆（展開後捲到看得見）。
  final _openKey = GlobalKey();

  /// 有執行中的工作時每秒重畫（用時跟著走）、展開的那一筆在跑時每 3 秒重讀日誌。
  Timer? _tick;
  var _ticks = 0;

  @override
  void initState() {
    super.initState();
    if (widget.controller.verify == null && !widget.controller.loadingVerify) {
      unawaited(widget.controller.loadVerify());
    }
    _focus(widget.focusJobId);
    _syncTick();
  }

  @override
  void didUpdateWidget(covariant TeamVerifyPanel old) {
    super.didUpdateWidget(old);
    if (widget.focusJobId != null && widget.focusJobId != old.focusJobId) _focus(widget.focusJobId);
    // 展開的那一筆剛結束：重讀一次完整的最後 200 行。
    final open = _open;
    if (open != null && _job(open)?.active == false && _logs.containsKey(open) && _wasActive.contains(open)) {
      _wasActive.remove(open);
      unawaited(_loadLog(open));
    }
    _syncTick();
  }

  /// 展開時還在跑的工作（結束時重讀日誌）。
  final _wasActive = <String>{};

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  TeamVerifyJob? _job(String id) => widget.controller.verify?.jobs.where((job) => job.jobId == id).firstOrNull;

  void _syncTick() {
    final running = widget.controller.verify?.jobs.any((job) => job.status == 'running') ?? false;
    if (running && _tick == null) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        _ticks++;
        final open = _open;
        if (open != null && _job(open)?.status == 'running' && _ticks % 3 == 0) unawaited(_loadLog(open));
        setState(() {});
      });
    } else if (!running && _tick != null) {
      _tick!.cancel();
      _tick = null;
    }
  }

  void _focus(String? id) {
    if (id == null) return;
    _toggle(id, open: true);
  }

  void _toggle(String id, {bool? open}) {
    final next = open ?? _open != id;
    setState(() => _open = next ? id : null);
    if (next) {
      if (_job(id)?.active ?? true) _wasActive.add(id);
      unawaited(_loadLog(id));
      _reveal();
    }
  }

  /// 展開的那一筆捲到看得見（日誌在清單下面時不會被切掉）；日誌讀到後再捲一次。
  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _openKey.currentContext;
      if (target != null && mounted) {
        unawaited(
          Scrollable.ensureVisible(
            target,
            duration: TapMotion.normal,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          ),
        );
      }
    });
  }

  Future<void> _loadLog(String id) async {
    if (_loadingLogs.contains(id)) return;
    _loadingLogs.add(id);
    try {
      final text = await widget.controller.verifyLog(id);
      if (!mounted) return;
      final first = !_logs.containsKey(id);
      setState(() {
        _logs[id] = text;
        _logErrors.remove(id);
      });
      if (first && _open == id) _reveal();
    } catch (failure) {
      if (mounted) setState(() => _logErrors[id] = teamFailure(failure, '读取日志'));
    } finally {
      _loadingLogs.remove(id);
    }
  }

  /// 「运行」：有成員在自己的 worktree 裡時先問照誰的工作目錄驗（第一項是專案目錄，即統籌所在的目錄），沒有時直接送。
  void _run(BuildContext anchor, TeamVerifyDefinition def) {
    final own = [
      for (final member in widget.summary.members)
        if (!member.isLeadershipSeat && member.useWorktree && !member.isStandby) member,
    ];
    if (own.isEmpty || !widget.summary.autoWorktree) {
      unawaited(_submit(def.name));
      return;
    }
    final rect = overlayRect(anchor);
    showContextMenu(
      anchor,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      items: [
        MenuEntry(id: 'project', label: '项目目录（统筹）', run: () => unawaited(_submit(def.name))),
        for (final member in own)
          MenuEntry(
            id: member.sessionId,
            label: '「${member.displayName}」的工作目录',
            hint: member.branch,
            run: () => unawaited(_submit(def.name, sessionId: member.sessionId)),
          ),
      ],
    );
  }

  Future<void> _submit(String name, {String? sessionId, bool rerun = false}) async {
    try {
      final reply = await widget.controller.requestVerify(name, sessionId: sessionId, rerun: rerun);
      if (!mounted || reply == null) return;
      final job = reply['job'] is Map ? TeamVerifyJob.fromJson((reply['job'] as Map).cast<String, dynamic>()) : null;
      final text = reply['cached'] == true && job != null && !job.active
          ? '相同内容已有结果：${verifyStatusLabel(job.status)}'
          : (reply['text'] as String?) ?? '已加入验证队列';
      showToast(context, '验证「$name」：$text');
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '运行验证'));
    }
  }

  /// 解析失敗／中斷驗證記錄的重跑目標（依原 requesters 與 branch 標示成員與分支，避免退回主目錄產生假綠燈）。
  ({String? sessionId, String label}) _rerunTarget(TeamVerifyJob job) {
    TeamMember? matched;
    for (final sid in job.requesters) {
      final found = widget.summary.memberBySession(sid);
      if (found != null && !found.isStandby && !found.sessionId.startsWith('pending:')) {
        matched = found;
        break;
      }
    }
    if (matched == null && job.branch.isNotEmpty && job.branch != 'HEAD') {
      matched = widget.summary.members
          .where(
            (member) => member.branch == job.branch && !member.isStandby && !member.sessionId.startsWith('pending:'),
          )
          .firstOrNull;
    }
    final branchText = job.branch.isEmpty ? null : (job.branch == 'HEAD' ? '分离的 HEAD' : job.branch);
    final parts = [if (matched != null) matched.displayName, ?branchText];
    final label = parts.isNotEmpty ? parts.join(' · ') : (job.sourceDir.isNotEmpty ? job.sourceDir : '原工作目录');
    return (sessionId: matched?.sessionId, label: label);
  }

  /// 帶 `rerunOf` 重跑指定歷史驗證記錄，鎖定原 worktree 與分支（防止退回專案主目錄誤報通過）。
  Future<void> _rerunJob(TeamVerifyJob job) async {
    if (_rerunning.contains(job.jobId) || widget.controller.verifyRequests.contains(job.name)) return;
    final target = _rerunTarget(job);
    setState(() => _rerunning.add(job.jobId));
    try {
      final reply = await widget.controller.space.api.post<Map<String, dynamic>>(
        '/teams/${Uri.encodeComponent(widget.controller.teamId)}/verify',
        {
          'name': job.name,
          'rerun': true,
          'rerunOf': job.jobId,
          if (target.sessionId != null) 'sessionId': target.sessionId,
        },
      );
      await widget.controller.loadVerify();
      if (!mounted) return;
      final created = reply['job'] is Map
          ? TeamVerifyJob.fromJson((reply['job'] as Map).cast<String, dynamic>())
          : null;
      final text = reply['cached'] == true && created != null && !created.active
          ? '相同内容已有结果：${verifyStatusLabel(created.status)}'
          : (reply['text'] as String?) ?? '已加入验证队列';
      showToast(context, '验证「${job.name}」（${target.label}）：$text');
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '重新运行验证'));
    } finally {
      if (mounted) setState(() => _rerunning.remove(job.jobId));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final report = widget.controller.verify;
        final error = widget.controller.verifyError;
        if (report == null) {
          return Center(
            child: Padding(
              padding: EdgeInsets.all(20 * k),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 10 * k,
                children: [
                  Text(
                    error == null ? '正在读取验证…' : '未能读取验证：$error',
                    textAlign: TextAlign.center,
                    style: TapText.sans(12.0, height: 18.0, color: error == null ? c.mutedFg : c.destructive),
                  ),
                  if (error != null)
                    TapButton(
                      label: '重试',
                      small: true,
                      busy: widget.controller.loadingVerify,
                      onPressed: widget.controller.loadingVerify
                          ? null
                          : () => unawaited(widget.controller.loadVerify()),
                    ),
                ],
              ),
            ),
          );
        }
        final groups = report.groups;
        Widget heading(String text) => Padding(
          padding: EdgeInsets.only(top: 6 * k, bottom: 8 * k),
          child: Text(
            text,
            style: TapText.sans(11.2, weight: FontWeight.w600, color: c.mutedFg),
          ),
        );
        return ListView(
          padding: EdgeInsets.all(12 * k),
          children: [
            heading('验证项目 (${report.definitions.length})'),
            if (error != null)
              Padding(
                padding: EdgeInsets.only(bottom: 8 * k),
                child: Text('未能读取最新的验证：$error', style: TapText.sans(11.4, color: c.destructive)),
              ),
            if (report.definitions.isEmpty)
              Padding(
                padding: EdgeInsets.only(bottom: 12 * k),
                child: Text(
                  '项目根目录的 tap-code.json 尚未配置验证项目。',
                  style: TapText.sans(12.0, height: 18.0, color: c.mutedFg),
                ),
              ),
            for (final def in report.definitions) _definitionRow(def, c, k),
            if (groups.running.isNotEmpty) ...[
              heading('正在执行 (${groups.running.length})'),
              for (final job in groups.running) _jobRow(job, report, c, k),
            ],
            if (groups.queued.isNotEmpty) ...[
              heading('排队中 (${groups.queued.length})'),
              for (final job in groups.queued) _jobRow(job, report, c, k),
            ],
            heading('最近的结果'),
            if (groups.recent.isEmpty)
              Text('尚无验证结果', style: TapText.sans(12.0, color: c.mutedFg))
            else
              for (final job in groups.recent) _jobRow(job, report, c, k),
          ],
        );
      },
    );
  }

  Widget _definitionRow(TeamVerifyDefinition def, TapColors c, double k) {
    final busy = widget.controller.verifyRequests.contains(def.name);
    return Container(
      margin: EdgeInsets.only(bottom: 8 * k),
      padding: EdgeInsets.all(9 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2 * k,
              children: [
                Text(
                  def.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.2, weight: FontWeight.w600, color: c.fg),
                ),
                Text(
                  def.command,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.mono(10.6, height: 15.0, color: c.mutedFg),
                ),
              ],
            ),
          ),
          Builder(
            builder: (anchor) =>
                TapButton(label: '运行', small: true, busy: busy, onPressed: busy ? null : () => _run(anchor, def)),
          ),
        ],
      ),
    );
  }

  Widget _jobRow(TeamVerifyJob job, TeamVerifyReport report, TapColors c, double k) {
    final open = _open == job.jobId;
    final color = verifyStatusColor(c, job.status);
    final position = report.queuePosition(job);
    // 執行中的用時照開始的時間每秒往上走（後端回的是讀取那一刻為止）。
    final duration = switch (job.status) {
      'queued' => null,
      'running' when job.startedAt != null => verifyDurationText(
        math.max(0, clock.now().millisecondsSinceEpoch - job.startedAt!),
      ),
      _ => verifyDurationText(job.durationMs),
    };
    final at = job.finishedAt ?? job.startedAt ?? job.queuedAt;
    final details = [
      if (position != null) '第 $position 位',
      if (at > 0) verifyTimeText(at),
      '要求者：${verifyRequestersText(job, widget.summary)}',
      if (job.branch.isNotEmpty) job.branch == 'HEAD' ? '分离的 HEAD' : job.branch,
      if (job.commit.isNotEmpty) job.commit.substring(0, job.commit.length.clamp(0, 7)),
    ].join(' · ');
    return Container(
      key: open ? _openKey : null,
      margin: EdgeInsets.only(bottom: 8 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: open ? mix(color, 0.4, c.border) : c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TeamTap(
            label: '${job.name}：${verifyStatusLabel(job.status)}，${open ? '收起日志' : '查看日志'}',
            selected: open,
            radius: TapSizes.radiusMd * k,
            onTap: () => _toggle(job.jobId),
            child: Padding(
              padding: EdgeInsets.all(9 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 3 * k,
                children: [
                  Row(
                    spacing: 6 * k,
                    children: [
                      Container(
                        width: 7 * k,
                        height: 7 * k,
                        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                      ),
                      Expanded(
                        child: Text(
                          job.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(12.0, weight: FontWeight.w600, color: c.fg),
                        ),
                      ),
                      Text(
                        verifyStatusLabel(job.status),
                        style: TapText.sans(11.2, weight: FontWeight.w600, color: color),
                      ),
                      if (duration != null) Text(duration, style: TapText.sans(11.0, color: c.mutedFg)),
                      TapIconView(open ? TapIcon.chevronUp : TapIcon.chevronDown, size: 12, color: c.mutedFg),
                    ],
                  ),
                  Text(
                    details,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(10.8, height: 15.5, color: c.mutedFg),
                  ),
                ],
              ),
            ),
          ),
          if (open) _logView(job, c, k),
        ],
      ),
    );
  }

  Widget _logView(TeamVerifyJob job, TapColors c, double k) {
    final text = _logs[job.jobId];
    final error = _logErrors[job.jobId];
    final touch = UiScale.touchOf(context);
    final body = text ?? (job.tail.isNotEmpty ? job.tail : null);
    final canRerun = job.failed || job.status == 'interrupted';
    final target = canRerun ? _rerunTarget(job) : null;
    final rerunning = _rerunning.contains(job.jobId) || widget.controller.verifyRequests.contains(job.name);
    final leadScope = TeamLeadScope.read(context);
    final prefillLeader =
        widget.onPrefillLeader ?? (leadScope == null ? null : (String text) => leadScope.prefillLeaderMessage(text));
    return Padding(
      padding: EdgeInsets.fromLTRB(9 * k, 0, 9 * k, 9 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          if (job.sourceDir.isNotEmpty) Text('快照来源：${job.sourceDir}', style: TapText.sans(11.0, color: c.mutedFg)),
          if (target != null)
            Text(
              '重跑目标：${target.label}',
              style: TapText.sans(11.0, height: 15.5, weight: FontWeight.w500, color: c.fg2),
            ),
          Container(
            constraints: BoxConstraints(maxHeight: (touch ? 240 : 260) * k),
            decoration: BoxDecoration(
              color: c.codeBg,
              border: Border.all(color: c.codeBorder, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: body == null
                ? Padding(
                    padding: EdgeInsets.all(10 * k),
                    child: Text(
                      error ?? '正在读取日志…',
                      style: TapText.sans(11.4, color: error != null ? c.destructive : c.mutedFg),
                    ),
                  )
                : SelectionArea(
                    child: SingleChildScrollView(
                      // 日誌從最後幾行看起：反過來排，一打開就停在最底下。
                      reverse: true,
                      padding: EdgeInsets.all(10 * k),
                      child: Text(
                        body.trimRight().isEmpty ? '（日志为空）' : body.trimRight(),
                        style: TapText.mono(10.8, height: 16.0, color: c.codeFg),
                      ),
                    ),
                  ),
          ),
          Wrap(
            spacing: 8 * k,
            runSpacing: 6 * k,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                error != null && body != null ? '未能读取最新的日志：$error' : '日志最后 200 行',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(10.8, color: error != null ? c.destructive : c.mutedFg),
              ),
              Wrap(
                spacing: 6 * k,
                runSpacing: 6 * k,
                children: [
                  if (body != null)
                    TapButton(
                      label: '复制',
                      icon: TapIcon.copy,
                      small: true,
                      onPressed: () {
                        unawaited(Clipboard.setData(ClipboardData(text: body)));
                        showToast(context, '已复制日志');
                      },
                    ),
                  if (canRerun && prefillLeader != null)
                    TapButton(
                      label: '发给统筹修复',
                      small: true,
                      onPressed: () {
                        final targetPart = target == null ? '' : '（${target.label}）';
                        prefillLeader('验证「${job.name}」${verifyStatusLabel(job.status)}$targetPart，请协助定位并修复。');
                      },
                    ),
                  if (canRerun)
                    TapButton(
                      label: '重新运行',
                      small: true,
                      busy: rerunning,
                      onPressed: rerunning ? null : () => unawaited(_rerunJob(job)),
                    ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}
