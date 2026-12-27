// 團隊統籌頁「待处理」統一彙總（純函式）：
// 結合團隊時間線的未決審批、暫停任務、看守異常、統籌無法接收通知，以及成員會話快照（GET /api/v1/sessions）裡的
// 啟動提示（信任資料夾、信任 hook、啟動選項）、終端等待（原生選單／terminalOnly 審批）與尚未入時間線的審批。
// 統籌頁「对话」底部待處理卡片、「团队动态」頂部置頂提醒、狀態列「N 待处理」與面板「需要处理」共用同一套口徑。
import '../api/models.dart' show Approval, Session;
import 'answered_wait.dart' show AnsweredWait, resumingAfterAnswer;
import 'approval_flow.dart' show WaitGrace, optionDecision;
import 'team.dart';

/// 待處理項目的來源與處理類型。
enum TeamPendingKind {
  /// 團隊時間線裡的未處理審批或提問（可直接卡片作答，或依規則開啟成員會話）。
  approval,

  /// 僅存在於成員會話快照、尚未出現在團隊時間線的審批或提問。
  sessionApproval,

  /// 成員啟動時停在信任資料夾畫面（`cli.prompt == 'trust'`，可於統籌頁直接呼叫 `/trust`）。
  startupTrust,

  /// 成員啟動時停在信任新 hook 畫面（`cli.prompt == 'hooks'`，可於統籌頁直接呼叫 `/trust-hooks`）。
  startupHooks,

  /// 成員啟動時停在其他選擇畫面（`cli.prompt == 'choice'`，如版本更新、登入、MCP、配色、條款；不自動選，開成員會話）。
  startupChoice,

  /// 成員 CLI 處於等待狀態且無結構化審批卡片（終端原生選單、`terminalOnly` 審批等；開成員會話）。
  terminalWaiting,

  /// 未被看守事故涵蓋的已暫停任務（重試、轉派、取消）。
  pausedTask,

  /// 看守未解除的異常事故（重發、提醒、轉派、查看最後回覆等）。
  watchdog,

  /// 統籌有待送通知但無法接收（頂部橫條計 1 項）。
  leaderUnavailable,
}

/// 待處理項目的視覺語意色調。
enum TeamPendingTone {
  /// 等你批准、確認或選擇（琥珀色）。
  waiting,

  /// 需回答提問（品牌色）。
  question,

  /// 嚴重阻礙、暫停或統籌無法接收通知（危險色）。
  critical,
}

/// 單一待處理項目，供統籌頁底部卡片與「团队动态」頂部置頂提醒共用。
class TeamPendingItem {
  const TeamPendingItem({
    required this.id,
    required this.kind,
    required this.memberName,
    required this.summary,
    required this.tone,
    this.sessionId,
    this.agent = '',
    this.taskId,
    this.taskCode,
    this.taskTitle,
    this.sinceMs = 0,
    this.terminalOnly = false,
    this.isScreenLeader = false,
    this.event,
    this.session,
    this.approval,
    this.task,
    this.attention,
    this.note,
  });

  final String id;
  final TeamPendingKind kind;
  final String? sessionId;
  final String memberName;
  final String agent;
  final String? taskId;
  final String? taskCode;
  final String? taskTitle;

  /// 一行簡體書面語事項摘要（供置頂提醒列顯示）。
  final String summary;

  /// 開始等待或建立的時間（Unix 毫秒）；未知時為 0。
  final int sinceMs;
  final TeamPendingTone tone;

  /// 是否僅能開啟成員會話於終端處理（不自動選擇、不另建 PTY 連線）。
  final bool terminalOnly;

  /// 是否屬於畫面上正在展示的那一席統籌自己（其卡片已由會話頁自身的 WaitingCard 呈現，底部不再重複渲染）。
  final bool isScreenLeader;

  final TeamEvent? event;
  final Session? session;
  final Approval? approval;
  final TeamTask? task;
  final TeamAttention? attention;

  /// 暫停的原因；時間線上有自己的暫停卡（[event]）時照那一則的文字，這裡是 null。
  final String? note;

  /// 是否可在統籌頁置頂提醒就地展開處理卡片（看守異常、統籌無法接收通知與畫面統籌自身審批點擊時改為定位）。
  bool get expandableInBar =>
      !isScreenLeader && kind != TeamPendingKind.watchdog && kind != TeamPendingKind.leaderUnavailable;

  /// 是否應顯示於統籌頁「对话」與「团队动态」底部待處理卡片區。
  bool get showInFooter =>
      !isScreenLeader && kind != TeamPendingKind.watchdog && kind != TeamPendingKind.leaderUnavailable;

  /// 卡片上方的一行標示（成員名稱 · 任務編號 · 任務標題）。
  String get cardHeading => [
    memberName,
    if (taskCode != null && taskCode!.isNotEmpty) taskCode!,
    if (taskTitle != null && taskTitle!.isNotEmpty) taskTitle!,
  ].join(' · ');
}

/// 成員會話是否仍在等待寬限期內（對齊會話頁 `WaitGrace.limit`：寬限內先不畫「终端中有待处理项」）。
/// 當後端未提供 `waitGraceSince`（例如 Claude Code、Codex）時，改用本機第一次看到該等待的本機時間 [localFirstSeenMs]
/// 計算 3 秒寬限，避免用戶端時鐘與伺服器時鐘偏差導致誤判。
bool isSessionInWaitGrace(int? waitGraceSince, int? nowMs, {int? localFirstSeenMs}) {
  if (nowMs == null) return false;
  if (waitGraceSince != null && waitGraceSince > 0) {
    final elapsed = nowMs - waitGraceSince;
    return elapsed >= 0 && elapsed < WaitGrace.limit.inMilliseconds;
  }
  if (localFirstSeenMs != null && localFirstSeenMs > 0) {
    final elapsed = nowMs - localFirstSeenMs;
    return elapsed >= 0 && elapsed < WaitGrace.limit.inMilliseconds;
  }
  return false;
}

/// 該成員會話目前是否處於「無後端 `waitGraceSince` 的一般終端等待」候選狀態（供宿主記錄本機首次看到的時間）。
bool isLocalWaitGraceCandidate(Session session) {
  if (session.status != 'running' || session.approval != null) return false;
  final cli = session.cli;
  if (cli == null || cli.state != 'waiting') return false;
  if (cli.prompt == 'trust' || cli.prompt == 'hooks' || cli.prompt == 'choice') return false;
  return cli.waitGraceSince == null || cli.waitGraceSince! <= 0;
}

/// 判斷某筆審批是否只能在成員終端處理（Codex `drive` 提問，或終端畫面審批認不出任何選項語意）。
bool isApprovalTerminalOnly(Approval approval) {
  if (approval.questions.isNotEmpty && approval.drive) return true;
  if (approval.screen && approval.questions.isEmpty && !approval.options.any((o) => optionDecision(o) != null)) {
    return true;
  }
  return false;
}

/// 將成員會話快照裡的 [Approval] 合成為未決 [TeamEvent]，以便完全復用 `TeamApprovalCard` 與 `TeamOps.decideApproval`。
TeamEvent syntheticApprovalEvent({
  required String teamId,
  required String sessionId,
  required Approval approval,
  String? taskId,
  int createdAt = 0,
}) => TeamEvent(
  seq: -1000000 - approval.id.hashCode.abs() % 500000,
  teamId: teamId,
  kind: 'approval',
  sessionId: sessionId,
  taskId: taskId,
  createdAt: approval.at ?? createdAt,
  payload: <String, dynamic>{
    'approvalId': approval.id,
    'tool': approval.tool,
    'summary': approval.summary,
    if (approval.detail != null) 'detail': approval.detail,
    if (approval.detailKind != null) 'detailKind': approval.detailKind,
    if (approval.fields.isNotEmpty)
      'fields': [
        for (final f in approval.fields) {'name': f.name, 'value': f.value},
      ],
    if (approval.sessionRule != null) 'sessionRule': approval.sessionRule,
    if (approval.questions.isNotEmpty)
      'questions': [
        for (final q in approval.questions)
          {
            'question': q.question,
            if (q.header != null) 'header': q.header,
            'multiSelect': q.multiSelect,
            'options': [
              for (final o in q.options) {'label': o.label, if (o.description != null) 'description': o.description},
            ],
          },
      ],
    if (approval.lead != null) 'lead': approval.lead,
    if (approval.toolUseId != null) 'toolUseId': approval.toolUseId,
    if (approval.drive) 'drive': true,
    if (approval.at != null) 'at': approval.at,
    if (approval.options.isNotEmpty)
      'options': [
        for (final o in approval.options)
          {'index': o.index, 'label': o.label, if (o.role != null) 'role': o.role, if (o.persist) 'persist': true},
      ],
    if (approval.screenFingerprint != null) 'screenFingerprint': approval.screenFingerprint,
    if (approval.supportsAmend) 'supportsAmend': true,
    if (approval.skippable) 'skippable': true,
    if (approval.truncated) 'truncated': true,
    'resolved': false,
  },
);

/// 從伺服器會話清單抽出團隊成員的即時「等使用者」項目（已排除畫面上那一席統籌，並與團隊時間線審批、看守事故去重）：
/// - 尚未投影進時間線的 `session.approval`（[includeSessionApprovals] 為 false 時略過，避免時間線未載入時與摘要審批數重複）；
/// - 啟動提示：`trust`（資料夾信任）、`hooks`（信任新的 hook）、`choice`（更新／登入／MCP／配色／條款等）；
/// - 終端等待：`cli.state == 'waiting'` 且無 `approval`、無 `prompt`、已過寬限期。
/// - 剛在統籌頁答過的審批與信任在 [answeredWaits]／[answeredApprovalIds] 寬限內不再重複或閃出終端等待。
List<TeamPendingItem> teamMemberSessionWaitings({
  required TeamSummary summary,
  required List<Session> sessions,
  required List<TeamEvent> events,
  required Map<String, TeamTask> tasks,
  bool watchdogEnabled = false,
  String? screenSessionId,
  int? nowMs,
  bool includeSessionApprovals = true,
  Map<String, AnsweredWait> answeredWaits = const {},
  Set<String> answeredApprovalIds = const {},
  Map<String, int> localWaitFirstSeenMs = const {},
}) {
  if (sessions.isEmpty) return const [];
  final screenSid = (screenSessionId != null && screenSessionId.isNotEmpty)
      ? screenSessionId
      : summary.connectedLeaderMember?.sessionId;
  final byId = <String, Session>{for (final s in sessions) s.id: s};

  // 時間線上所有曾出現的審批（含已處理）與仍未決的成員會話：
  // 合成 sessionApproval 須排除任何時間線已有（包含剛標記已處理、快照尚未清掉）的 approvalId，避免答完又閃回。
  final seenTimelineApprovalIds = <String>{};
  final openApprovalSessions = <String>{};
  for (final ev in events) {
    if (ev.kind != 'approval') continue;
    if (ev.approvalId case final id? when id.isNotEmpty) seenTimelineApprovalIds.add(id);
    if (!ev.approvalResolved) {
      if (ev.sessionId case final sid? when sid.isNotEmpty) openApprovalSessions.add(sid);
    }
  }

  // 看守已建立「等待批准／等待回答」事故的成員會話（不覆蓋明確的啟動提示 trust/hooks/choice）。
  final watchdogWaitingSessions = <String>{};
  if (watchdogEnabled) {
    for (final att in unresolvedWatchdogAttentions(events, tasks, watchdogEnabled: true)) {
      if ((att.kind == 'awaitingApproval' || att.kind == 'awaitingAnswer') &&
          att.sessionId != null &&
          att.sessionId!.isNotEmpty) {
        watchdogWaitingSessions.add(att.sessionId!);
      }
    }
  }

  final out = <TeamPendingItem>[];
  final members = [...summary.activeMembers]..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
  for (final member in members) {
    final sid = member.sessionId;
    if (sid.isEmpty || sid.startsWith('pending:') || sid == screenSid) continue;
    final session = byId[sid];
    if (session == null || session.status != 'running') continue;

    final task = member.taskId != null && member.taskId!.isNotEmpty ? tasks[member.taskId!] : null;
    final activeTask = task != null && task.status != 'done' && task.status != 'cancelled' ? task : null;
    final name = leaderPendingMemberTitle(member);
    final answered = answeredWaits[sid];

    // 1. 會話快照已有審批，但團隊時間線裡尚未收錄該 approvalId（含已處理）。
    final approval = session.approval;
    if (approval != null) {
      if (!includeSessionApprovals) continue;
      if (seenTimelineApprovalIds.contains(approval.id) || answeredApprovalIds.contains(approval.id)) continue;
      final asking = approval.questions.isNotEmpty;
      final terminalOnly = isApprovalTerminalOnly(approval);
      final summaryText = asking
          ? (terminalOnly ? '提问待在终端回答' : '需要回答提问')
          : approval.tool.isNotEmpty
          ? '等待批准 · ${approval.tool}'
          : '等待批准';
      final synthetic = syntheticApprovalEvent(
        teamId: summary.id,
        sessionId: sid,
        approval: approval,
        taskId: activeTask?.id,
        createdAt: approval.at ?? session.cli?.since ?? 0,
      );
      out.add(
        TeamPendingItem(
          // 與時間線審批一律共用 `approval:<approvalId>`，時間線追上時不重建卡片或清掉正在輸入的文字。
          id: 'approval:${approval.id}',
          kind: TeamPendingKind.sessionApproval,
          sessionId: sid,
          memberName: name,
          agent: member.agent,
          taskId: activeTask?.id,
          taskCode: activeTask?.code,
          taskTitle: activeTask?.title,
          summary: summaryText,
          sinceMs: approval.at ?? session.cli?.since ?? 0,
          tone: asking ? TeamPendingTone.question : TeamPendingTone.waiting,
          terminalOnly: terminalOnly,
          event: synthetic,
          session: session,
          approval: approval,
          task: activeTask,
        ),
      );
      continue;
    }

    // 2. 成員 CLI 在等你（`cli.state == 'waiting'`）。
    final cli = session.cli;
    if (cli == null || cli.state != 'waiting') continue;
    // 若剛在統籌頁答過同一輪等待（審批或啟動信任），於寬限內不再重複列出或閃出終端等待；若 since 變了代表新一次等待。
    if (resumingAfterAnswer(answered, true, cli.since)) continue;
    // 若團隊時間線已有該成員未決審批，不重複衍生啟動提示或終端等待。
    if (openApprovalSessions.contains(sid)) continue;

    final prompt = cli.prompt;
    if (prompt == 'trust') {
      out.add(
        TeamPendingItem(
          id: 'startup:$sid:trust',
          kind: TeamPendingKind.startupTrust,
          sessionId: sid,
          memberName: name,
          agent: member.agent,
          taskId: activeTask?.id,
          taskCode: activeTask?.code,
          taskTitle: activeTask?.title,
          summary: '待确认信任文件夹',
          sinceMs: cli.since,
          tone: TeamPendingTone.waiting,
          terminalOnly: false,
          session: session,
          task: activeTask,
        ),
      );
      continue;
    }
    if (prompt == 'hooks') {
      out.add(
        TeamPendingItem(
          id: 'startup:$sid:hooks',
          kind: TeamPendingKind.startupHooks,
          sessionId: sid,
          memberName: name,
          agent: member.agent,
          taskId: activeTask?.id,
          taskCode: activeTask?.code,
          taskTitle: activeTask?.title,
          summary: '待确认信任新的 hook',
          sinceMs: cli.since,
          tone: TeamPendingTone.waiting,
          terminalOnly: false,
          session: session,
          task: activeTask,
        ),
      );
      continue;
    }
    if (prompt == 'choice') {
      out.add(
        TeamPendingItem(
          id: 'startup:$sid:choice',
          kind: TeamPendingKind.startupChoice,
          sessionId: sid,
          memberName: name,
          agent: member.agent,
          taskId: activeTask?.id,
          taskCode: activeTask?.code,
          taskTitle: activeTask?.title,
          summary: '启动选项待确认（需打开会话）',
          sinceMs: cli.since,
          tone: TeamPendingTone.waiting,
          terminalOnly: true,
          session: session,
          task: activeTask,
        ),
      );
      continue;
    }

    // 3. 一般終端等待（原生選單、terminalOnly 審批等）：寬限期內先不列（後端無 waitGraceSince 時改用本機首見時間），已被看守等待事故涵蓋者不重複計。
    if (isSessionInWaitGrace(cli.waitGraceSince, nowMs, localFirstSeenMs: localWaitFirstSeenMs[sid])) continue;
    if (watchdogWaitingSessions.contains(sid)) continue;
    out.add(
      TeamPendingItem(
        id: 'waiting:$sid',
        kind: TeamPendingKind.terminalWaiting,
        sessionId: sid,
        memberName: name,
        agent: member.agent,
        taskId: activeTask?.id,
        taskCode: activeTask?.code,
        taskTitle: activeTask?.title,
        summary: cli.screenApprovals ? '终端确认待处理（需打开会话）' : '终端菜单待选择（需打开会话）',
        sinceMs: cli.since,
        tone: TeamPendingTone.waiting,
        terminalOnly: true,
        session: session,
        task: activeTask,
      ),
    );
  }
  return out;
}

/// 統籌頁「待处理」完整清單：整合團隊時間線、任務、看守與成員會話即時等待狀態，依優先度與等待時間穩定排序。
/// 排除畫面上正在展示的那一席統籌自己的審批／等待（其由會話頁自身的 `WaitingCard` 呈現）；其餘所有項目皆列入。
List<TeamPendingItem> teamPendingItems({
  required TeamSummary summary,
  required List<TeamEvent> events,
  required Map<String, TeamTask> tasks,
  List<Session> sessions = const [],
  bool watchdogEnabled = false,
  String? screenSessionId,
  int? nowMs,
  bool includeSessionApprovals = true,
  Map<String, AnsweredWait> answeredWaits = const {},
  Set<String> answeredApprovalIds = const {},
  Map<String, int> localWaitFirstSeenMs = const {},
}) {
  final screenSid = (screenSessionId != null && screenSessionId.isNotEmpty)
      ? screenSessionId
      : summary.connectedLeaderMember?.sessionId;
  final bySessionId = <String, Session>{for (final s in sessions) s.id: s};
  final waitings = teamMemberSessionWaitings(
    summary: summary,
    sessions: sessions,
    events: events,
    tasks: tasks,
    watchdogEnabled: watchdogEnabled,
    screenSessionId: screenSid,
    nowMs: nowMs,
    includeSessionApprovals: includeSessionApprovals,
    answeredWaits: answeredWaits,
    answeredApprovalIds: answeredApprovalIds,
    localWaitFirstSeenMs: localWaitFirstSeenMs,
  );
  final open = teamOpenIssues(
    events,
    tasks,
    watchdogEnabled: watchdogEnabled,
    approvalIds: {...answeredApprovalIds, for (final item in waitings) ?item.approval?.id},
  );
  final out = <TeamPendingItem>[];

  // 1. 團隊時間線裡的未決審批與暫停任務（畫面統籌自身的未決審批標記 isScreenLeader，供置頂提醒對齊總數而不重複畫底部卡）。
  for (final ev in events) {
    final sid = ev.sessionId;
    if (ev.kind == 'approval' && !ev.approvalResolved) {
      final isScreenLead = sid != null && sid == screenSid;
      final approval = ev.approval;
      final member = sid == null ? null : summary.memberBySession(sid);
      final task = ev.taskId == null ? null : tasks[ev.taskId];
      final asking = ev.approvalQuestions.isNotEmpty;
      final terminalOnly = approval != null && isApprovalTerminalOnly(approval);
      final tool = (ev.approvalTool ?? '').trim();
      final summaryText = asking
          ? (terminalOnly ? '提问待在终端回答' : '需要回答提问')
          : terminalOnly
          ? '审批需在终端选择'
          : tool.isNotEmpty
          ? '等待批准 · $tool'
          : '等待批准';
      out.add(
        TeamPendingItem(
          id: ev.approvalId != null && ev.approvalId!.isNotEmpty ? 'approval:${ev.approvalId}' : 'event:${ev.seq}',
          kind: TeamPendingKind.approval,
          sessionId: sid,
          memberName: leaderPendingMemberTitle(member),
          agent: member?.agent ?? (sid == null ? '' : bySessionId[sid]?.agent ?? ''),
          taskId: task?.id ?? ev.taskId,
          taskCode: task?.code ?? ev.taskCode,
          taskTitle: task?.title ?? ev.taskTitle,
          summary: summaryText,
          sinceMs: approval?.at ?? ev.createdAt,
          tone: asking ? TeamPendingTone.question : TeamPendingTone.waiting,
          terminalOnly: terminalOnly,
          isScreenLeader: isScreenLead,
          event: ev,
          session: sid == null ? null : bySessionId[sid],
          approval: approval,
          task: task,
        ),
      );
    } else if (open.pauses.contains(ev.seq)) {
      final isScreenLead = sid != null && sid == screenSid;
      final member = sid == null ? null : summary.memberBySession(sid);
      final task = ev.taskId == null ? null : tasks[ev.taskId];
      final code = task?.code ?? ev.taskCode;
      out.add(
        TeamPendingItem(
          id: 'paused:${ev.taskId ?? 'none'}:${ev.seq}',
          kind: TeamPendingKind.pausedTask,
          sessionId: sid,
          memberName: leaderPendingMemberTitle(member),
          agent: member?.agent ?? (sid == null ? '' : bySessionId[sid]?.agent ?? ''),
          taskId: ev.taskId,
          taskCode: code,
          taskTitle: task?.title ?? ev.taskTitle,
          summary: code != null && code.isNotEmpty ? '任务 $code 已暂停' : '任务已暂停',
          sinceMs: ev.createdAt,
          tone: TeamPendingTone.critical,
          isScreenLeader: isScreenLead || ev.taskId == null,
          event: ev,
          session: sid == null ? null : bySessionId[sid],
          task: task,
        ),
      );
    }
  }

  // 時間線上沒有暫停卡的已暫停任務（例如拒絕權限請求造成的）。
  for (final task in open.tasks) {
    final sid = task.assigneeSessionId;
    final member = sid == null ? null : summary.memberBySession(sid);
    final cause = events.where((ev) => ev.taskId == task.id && ev.approvalDecision == 'deny' && ev.resolvesApproval);
    out.add(
      TeamPendingItem(
        id: 'paused:${task.id}',
        kind: TeamPendingKind.pausedTask,
        sessionId: sid,
        memberName: leaderPendingMemberTitle(member),
        agent: member?.agent ?? (sid == null ? '' : bySessionId[sid]?.agent ?? ''),
        taskId: task.id,
        taskCode: task.code,
        taskTitle: task.title,
        summary: task.code.isEmpty ? '任务已暂停' : '任务 ${task.code} 已暂停',
        note: cause.lastOrNull?.text,
        sinceMs: task.updatedAt,
        tone: TeamPendingTone.critical,
        session: sid == null ? null : bySessionId[sid],
        task: task,
      ),
    );
  }

  // 2. 成員會話快照裡的即時等待（啟動提示、終端等待、尚未投影進時間線的審批）。
  out.addAll(waitings);

  // 3. 看守未解除的異常事故（已去重，見 [teamOpenIssues]）與統籌無法接收通知。
  if (watchdogEnabled) {
    for (final att in open.attentions) {
      final task = att.taskId.isNotEmpty ? tasks[att.taskId] : null;
      final sid = att.sessionId ?? task?.assigneeSessionId;
      final member = sid == null ? null : summary.memberBySession(sid);
      final reason = att.reason.trim().isNotEmpty ? att.reason.trim() : _watchdogKindFallback(att.kind);
      final tone = att.isWaiting
          ? TeamPendingTone.waiting
          : att.isCritical
          ? TeamPendingTone.critical
          : TeamPendingTone.waiting;
      out.add(
        TeamPendingItem(
          id: 'watchdog:${att.id.isNotEmpty ? att.id : '${att.taskId}:${att.kind}'}',
          kind: TeamPendingKind.watchdog,
          sessionId: sid,
          memberName: member != null ? leaderPendingMemberTitle(member) : '成员',
          agent: member?.agent ?? '',
          taskId: task?.id ?? (att.taskId.isNotEmpty ? att.taskId : null),
          taskCode: task?.code,
          taskTitle: task?.title,
          summary: reason,
          sinceMs: att.since,
          tone: tone,
          task: task,
          attention: att,
        ),
      );
    }
    if (summary.watchdog?.isLeaderUnavailable ?? false) {
      final lead = summary.effectiveLeader ?? summary.connectedLeaderMember;
      final wd = summary.watchdog!;
      out.add(
        TeamPendingItem(
          id: 'leader-unavailable',
          kind: TeamPendingKind.leaderUnavailable,
          sessionId: lead?.sessionId,
          memberName: '统筹',
          agent: lead?.agent ?? '',
          summary: wd.pendingLeaderNotices > 0 ? '统筹无法接收通知（${wd.pendingLeaderNotices} 条待送达）' : '统筹无法接收通知',
          sinceMs: wd.oldestPendingAt ?? 0,
          tone: TeamPendingTone.critical,
        ),
      );
    }
  }

  int priority(TeamPendingKind kind) => switch (kind) {
    TeamPendingKind.leaderUnavailable => 0,
    TeamPendingKind.approval || TeamPendingKind.sessionApproval => 1,
    TeamPendingKind.startupTrust ||
    TeamPendingKind.startupHooks ||
    TeamPendingKind.startupChoice ||
    TeamPendingKind.terminalWaiting => 2,
    TeamPendingKind.pausedTask || TeamPendingKind.watchdog => 3,
  };

  out.sort((a, b) {
    final p = priority(a.kind).compareTo(priority(b.kind));
    if (p != 0) return p;
    // 沒有時間的排在後面。不用 `1 << 62` 代替沒有時間：網頁版（JavaScript）的位移只有 32 位元，`1 << 62` 是 0。
    final aKnown = a.sinceMs > 0;
    final bKnown = b.sinceMs > 0;
    final t = aKnown != bKnown ? (aKnown ? -1 : 1) : (aKnown ? a.sinceMs.compareTo(b.sinceMs) : 0);
    if (t != 0) return t;
    return a.id.compareTo(b.id);
  });
  return out;
}

String _watchdogKindFallback(String kind) => switch (kind) {
  'awaitingApproval' => '等待批准',
  'awaitingAnswer' => '等待回答',
  'awaitingInstruction' => '已汇报进度，等待指示',
  'noProgress' => '长时间无进展',
  'notStarted' => '任务尚未启动',
  'noConclusion' => '未回报结论',
  'roundLimit' => '达到轮次上限',
  _ => '任务需要关注',
};

/// 格式化待處理事項的等待時長（簡體書面語，全部由傳入的 [nowMs] 計算以利測試固定時間）。
String teamPendingWaitText(int? sinceMs, {required int nowMs}) {
  if (sinceMs == null || sinceMs <= 0) return '';
  final diffMs = nowMs - sinceMs;
  if (diffMs < 60 * 1000) return '刚刚';
  final minutes = diffMs ~/ (60 * 1000);
  if (minutes < 60) return '$minutes 分钟';
  final hours = minutes ~/ 60;
  if (hours < 24) return '$hours 小时';
  final days = hours ~/ 24;
  return '$days 天';
}
