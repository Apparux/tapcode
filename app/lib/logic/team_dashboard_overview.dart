// 團隊面板「概览」分頁（狀態卡與依急迫度排序的精簡清單）的純函式：
// 團隊情境狀態、狀態卡與成員條排序、進行中驗證、單行需要处理主原因、兩行进行中、依急迫度排序的需求与批次分組、手機精簡指標一行。
import 'dart:math' as math;

import '../api/models.dart' show CliState;

import 'format.dart' show retryText;
import 'team.dart';
import 'team_dashboard.dart';
import 'team_dashboard_blocks.dart' show DashboardMember, batchTimeText, isDashboardMemberInVacationGroup;
import 'team_pill.dart' show TeamBatchPhase, TeamBatchVerify, teamBatchPhase, teamBatchVerify, teamLeaderSession;
import 'team_session.dart' show teamActiveCount;

/// 「当前批次」卡要顯示的彙總資訊。
class CurrentBatchOverview {
  const CurrentBatchOverview({
    required this.batch,
    required this.phase,
    required this.phaseText,
    required this.headerText,
    required this.countsText,
    this.requirementIds = const [],
    this.requirementsText,
    this.timeText,
    this.moreBatches = 0,
    this.verify,
  });

  final DashboardBatch batch;
  final TeamBatchPhase phase;

  /// 階段文字（开发中、整合中、整合验证 n/m、待合入、验证未通过、验证已中断）。
  final String phaseText;

  /// 卡片第一行標題（如「B4 面板改造 · 开发中 · 6/7」）。
  final String headerText;

  /// 進度計數（如「6/7」）。
  final String countsText;

  /// 涉及的需求編號（去重保序）。
  final List<String> requirementIds;

  /// 涉及需求行（如「涉及 R9、R11」）；沒有時為 null。
  final String? requirementsText;

  /// 開始時間與已進行時長（如「开始于 12/06 · 已进行 2 天」）；算不出時為 null。
  final String? timeText;

  /// 其餘未結束批次數。
  final int moreBatches;

  /// 若已計算驗證快照，保留供狀態色或讀屏使用。
  final TeamBatchVerify? verify;
}

/// 成員頁狀態快篩條件（與概覽頂部「实时脉搏条」聯動）。
enum DashboardMemberFilter {
  all('全部'),
  attention('需关注'),
  working('工作中'),
  idle('空闲'),
  vacation('已休假');

  const DashboardMemberFilter(this.label);
  final String label;
}

/// 判斷面板成員是否符合指定狀態快篩條件。
bool memberMatchesDashboardFilter(DashboardMember member, DashboardMemberFilter filter, {TeamSummary? team}) {
  if (filter == DashboardMemberFilter.all) return true;
  final onVacation = isDashboardMemberInVacationGroup(member, team: team);
  final st = member.state;
  final waiting = st.liveState == 'waiting_approval' || st.attention?.waiting == true;
  final needsAttention =
      waiting || st.liveState == 'quota_exhausted' || st.liveState == 'blocked' || st.attention != null;
  return switch (filter) {
    DashboardMemberFilter.all => true,
    DashboardMemberFilter.attention => needsAttention,
    DashboardMemberFilter.working => !onVacation && !needsAttention && st.liveState == 'running',
    DashboardMemberFilter.idle => !onVacation && !needsAttention && st.liveState != 'running',
    DashboardMemberFilter.vacation => onVacation,
  };
}

/// 統計各狀態快篩分桶的成員數量（供成員頁狀態快篩微標顯示）。
Map<DashboardMemberFilter, int> dashboardMemberFilterCounts(List<DashboardMember> members, {TeamSummary? team}) => {
  for (final filter in DashboardMemberFilter.values)
    filter: members.where((m) => memberMatchesDashboardFilter(m, filter, team: team)).length,
};

/// 批次階段對應的中文說明文字（與團隊工作膠囊一致）。
String batchPhaseLabel(TeamBatchPhase phase, {TeamBatchVerify? verify}) => switch (phase) {
  TeamBatchPhase.developing => '开发中',
  TeamBatchPhase.integrating => '整合中',
  TeamBatchPhase.verifying => verify != null && verify.total > 0 ? '整合验证 ${verify.passed}/${verify.total}' : '整合验证中',
  TeamBatchPhase.ready => '待合入',
  TeamBatchPhase.failed => '验证未通过',
  TeamBatchPhase.interrupted => '验证已中断',
};

/// 計算任意開放中批次（含並行多批）的真實階段與顯示文字（與工作膠囊共用的 [teamBatchPhase] 口徑）。
/// 已結束批次（`merged`／`cancelled`）回傳 null。
({TeamBatchPhase phase, String label, TeamBatchVerify? verify})? dashboardBatchPhaseInfo(
  DashboardBatch batch, {
  TeamSummary? team,
  TeamVerifyReport? verify,
}) {
  if (batch.status != 'running' && batch.status != 'integrating') return null;
  final liveBatch = team?.openBatches.where((b) => b.id == batch.id).firstOrNull;
  if (liveBatch != null) {
    final vp = teamBatchVerify(liveBatch, verify, isLeader: teamLeaderSession(team!));
    final phase = teamBatchPhase(liveBatch, vp);
    return (phase: phase, label: batchPhaseLabel(phase, verify: vp), verify: vp);
  }
  final phase = batch.status == 'integrating' ? TeamBatchPhase.integrating : TeamBatchPhase.developing;
  return (phase: phase, label: batchPhaseLabel(phase), verify: null);
}

/// 挑出「当前批次」並組合卡片文字；沒有進行中或整合中的批次時回傳 null。
///
/// 排序規則與工作膠囊一致：整合中的批次優先，其次依最近開始時間排序。
/// 若同時傳入即時 [team]（含 `openBatches`）與驗證清單 [verify]，階段沿用 [teamBatchPhase]。
CurrentBatchOverview? dashboardCurrentBatch(
  DashboardProgress progress, {
  TeamSummary? team,
  TeamVerifyReport? verify,
  required int now,
  required int tz,
}) {
  final openBatches = [
    for (final batch in progress.batches)
      if (batch.status == 'running' || batch.status == 'integrating') batch,
  ];
  if (openBatches.isEmpty) return null;

  final liveById = <String, TeamBatch>{
    if (team != null)
      for (final batch in team.openBatches) batch.id: batch,
  };
  openBatches.sort((a, b) {
    final aInt = a.status == 'integrating';
    final bInt = b.status == 'integrating';
    if (aInt != bInt) return aInt ? -1 : 1;
    // 與團隊工作膠囊一致：優先照即時摘要的 updatedAt 挑最近有動靜的批次，沒有時退回 startedAt。
    final aAt = liveById[a.id]?.updatedAt ?? a.startedAt ?? 0;
    final bAt = liveById[b.id]?.updatedAt ?? b.startedAt ?? 0;
    final byAt = bAt.compareTo(aAt);
    if (byAt != 0) return byAt;
    final byStart = (b.startedAt ?? 0).compareTo(a.startedAt ?? 0);
    if (byStart != 0) return byStart;
    return a.id.compareTo(b.id);
  });

  final current = openBatches.first;
  TeamBatchPhase phase;
  TeamBatchVerify? verifyProgress;
  final liveBatch = liveById[current.id];
  if (liveBatch != null) {
    verifyProgress = teamBatchVerify(liveBatch, verify, isLeader: teamLeaderSession(team!));
    phase = teamBatchPhase(liveBatch, verifyProgress);
  } else {
    phase = current.status == 'integrating' ? TeamBatchPhase.integrating : TeamBatchPhase.developing;
  }

  final phaseText = batchPhaseLabel(phase, verify: verifyProgress);
  final hasPlanned = current.tasks.planned > 0;
  final countsText = hasPlanned ? '${current.tasks.done}/${current.tasks.planned}' : '';
  // 階段本身已帶比例（如「整合验证 1/3」）時，將任務進度標成「任务 1/3」避免兩個比例並列造成混淆；計畫任務為 0 時不寫 0/0。
  final headerCounts = !hasPlanned
      ? ''
      : phase == TeamBatchPhase.verifying && verifyProgress != null && verifyProgress.total > 0
      ? '任务 $countsText'
      : countsText;
  final title = [current.id, current.title].where((part) => part.isNotEmpty).join(' ');
  final headerText = [
    if (title.isNotEmpty) title else '当前批次',
    phaseText,
    if (headerCounts.isNotEmpty) headerCounts,
  ].join(' · ');

  // 彙整本批次涉及的需求：先取批次本身的 requirementId，再補上本批次進行中任務所屬需求（去重保序）。
  final reqIds = <String>[];
  void addReq(String? id) {
    final trimmed = id?.trim() ?? '';
    if (trimmed.isNotEmpty && !reqIds.contains(trimmed)) reqIds.add(trimmed);
  }

  addReq(current.requirementId);
  for (final task in progress.open) {
    if (task.batchId == current.id) addReq(task.requirementId);
  }
  String? reqText;
  if (reqIds.isNotEmpty) {
    if (reqIds.length <= 4) {
      reqText = '涉及 ${reqIds.join('、')}';
    } else {
      reqText = '涉及 ${reqIds.take(4).join('、')} 等 ${reqIds.length} 项';
    }
  }

  return CurrentBatchOverview(
    batch: current,
    phase: phase,
    phaseText: phaseText,
    headerText: headerText,
    countsText: countsText,
    requirementIds: reqIds,
    requirementsText: reqText,
    timeText: batchTimeText(current, now: now, tz: tz),
    moreBatches: openBatches.length - 1,
    verify: verifyProgress,
  );
}

/// 取純文字命令的第一個非空行並壓縮多餘空白，供單行「当前：…」顯示。
String? extractSingleLineStep(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  for (final rawLine in raw.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (line.isNotEmpty) return line;
  }
  return null;
}

/// 進行中任務的「当前：…」內容（優先目前的命令／工具，其次最新回覆的第一行純文字摘要）。
///
/// 僅在對應成員工作中（`member.isWorking`）時採用：成員有 `taskId` 時必須與本任務一致；`taskId` 為空時僅接受已送達且執行中／等待批准的任務，
/// 避免把使用者直接 @ 成員聊天的命令串到尚未送達（`pending`）或已暫停（`blocked`）的任務。
String? openTaskCurrentStep(OpenTask task, TeamSummary? team) {
  final assignee = task.assignee;
  if (team == null || assignee == null || assignee.isEmpty) return null;
  final member = team.memberBySession(assignee);
  if (member == null || !member.isWorking) return null;
  final memberTaskId = member.taskId?.trim() ?? '';
  if (memberTaskId.isNotEmpty) {
    if (memberTaskId != task.taskId) return null;
  } else {
    final activeTask = task.status == 'running' || task.status == 'waiting_approval';
    if (!activeTask || task.delivered == null) return null;
  }

  final activityLine = extractSingleLineStep(member.activity?.text);
  if (activityLine != null) return activityLine;
  final progressText = member.progress?.text;
  if (progressText == null || progressText.isEmpty) return null;
  final preview = progressPreviewLine(progressText);
  return preview.isEmpty ? null : preview;
}

/// 查找進行中任務負責成員的 CLI 代理類型（供成員小頭像使用）。
String? openTaskMemberAgent(OpenTask task, {TeamSummary? team, List<DashboardMember> members = const []}) {
  final assignee = task.assignee;
  if (assignee == null || assignee.isEmpty) return null;
  final live = team?.memberBySession(assignee);
  if (live != null && live.agent.isNotEmpty) return live.agent;
  final fallback = members.where((m) => m.sessionId == assignee).firstOrNull;
  if (fallback != null && fallback.agent.isNotEmpty) return fallback.agent;
  return null;
}

/// 需求主題的即時狀態（固定規則推導，不依賴模型）。
enum RequirementTopicStatus {
  waitingApproval('等待你批准'),
  stuck('卡住'),
  paused('已暂停'),
  inProgress('推进中'),
  notStarted('未开始'),
  done('已完成'),
  cancelled('已取消');

  const RequirementTopicStatus(this.label);

  final String label;
}

/// 找出屬於 [requirement] 的未完成任務（任務明確標註 `requirementId` 時只依該欄位歸屬；未標註時再退回比對該需求名下批次的 `batchId`）。
List<OpenTask> openTasksForRequirement(
  DashboardRequirement requirement,
  List<DashboardBatch> batches,
  List<OpenTask> openTasks,
) {
  final batchIds = {
    for (final batch in batches)
      if (batch.requirementId == requirement.id) batch.id,
  };
  return [
    for (final task in openTasks)
      if (task.requirementId != null && task.requirementId!.isNotEmpty
          ? task.requirementId == requirement.id
          : (task.batchId != null && batchIds.contains(task.batchId)))
        task,
  ];
}

/// 需求主題狀態的固定推導規則：
/// 1. 需求本身標記為 `done` → `done`（「已完成」）；
/// 2. 需求本身標記為 `cancelled` → `cancelled`（「已取消」）；
/// 3. 該需求關聯的任一未完成任務在等你批准／回答（`awaitingYou`）→ `waitingApproval`（「等待你批准」）；
/// 4. 該需求關聯的任一未完成任務異常卡住（`stuck`），或計數 `tasks.stuck > 0` → `stuck`（「卡住」）；
/// 5. 該需求關聯的任一未完成任務已暫停（`blocked`）→ `paused`（「已暂停」，中性色，與「需要处理」暫停列一致）；
/// 6. 該需求底下有未結束批次（`running`／`integrating`）、有未完成任務、或 `tasks.open > 0`／`tasks.done > 0` → `inProgress`（「推进中」）；
/// 7. 其餘 → `notStarted`（「未开始」）。
RequirementTopicStatus requirementTopicStatus(
  DashboardRequirement requirement, {
  required List<DashboardBatch> batches,
  required List<OpenTask> openTasks,
}) {
  if (requirement.status == 'done') return RequirementTopicStatus.done;
  if (requirement.status == 'cancelled') return RequirementTopicStatus.cancelled;
  final related = openTasksForRequirement(requirement, batches, openTasks);
  if (related.any((task) => task.awaitingYou)) return RequirementTopicStatus.waitingApproval;
  final hasIncidentStuck = related.any((task) => task.incidents.any((incident) => !incident.waiting));
  final hasBlocked = related.any((task) => task.blocked);
  if (hasIncidentStuck || (!hasBlocked && requirement.tasks.stuck > 0)) {
    return RequirementTopicStatus.stuck;
  }
  if (hasBlocked) {
    return RequirementTopicStatus.paused;
  }
  final hasOpenBatch = batches.any(
    (batch) => batch.requirementId == requirement.id && (batch.status == 'running' || batch.status == 'integrating'),
  );
  if (hasOpenBatch || related.isNotEmpty || requirement.tasks.open > 0 || requirement.tasks.done > 0) {
    return RequirementTopicStatus.inProgress;
  }
  return RequirementTopicStatus.notStarted;
}

/// 需求主題下正在執行任務的「当前：…」說明；若無正在跑的關聯任務（含僅剩尚未送達／已暫停任務，或舊後端缺 `requirementId`/`batchId`）則回傳 null。
String? requirementCurrentStep(
  DashboardRequirement requirement, {
  required List<DashboardBatch> batches,
  required List<OpenTask> openTasks,
  TeamSummary? team,
}) {
  if (requirement.status == 'done' || requirement.status == 'cancelled') return null;
  final related = openTasksForRequirement(requirement, batches, openTasks);
  if (related.isEmpty) return null;
  // 只從正在執行或等待批准的任務取「当前：…」，不把尚未送達（pending）或已暫停（blocked）任務寫成正在進行。
  final active = [
    for (final task in related)
      if (task.status == 'running' || task.status == 'waiting_approval') task,
  ];
  if (active.isEmpty) return null;
  // 優先正在正常推進中的任務（非卡住），其次其餘活躍任務。
  final running = [
    for (final task in active)
      if (!openTaskNeedsAttention(task)) task,
  ];
  final candidates = running.isNotEmpty ? running : active;
  for (final task in candidates) {
    final step = openTaskCurrentStep(task, team);
    if (step != null) return '当前：$step';
  }
  final first = candidates.first;
  final fallbackTitle = [first.code, first.title].where((s) => s.trim().isNotEmpty).join(' ');
  return fallbackTitle.isEmpty ? null : '当前：$fallbackTitle';
}

/// 手機概览最底部的精簡一行指標（如「近 7 天：完成 46 · 首次通过 72% · 返工 25%」）。
String mobileHeadlineSummaryText(DashboardHeadline headline, DashboardRange range) {
  final done = headline.tasksDone.value == null ? '—' : '${headline.tasksDone.value!.round()}';
  final firstPass = headline.verifyFirstPassRate.value == null
      ? '—'
      : dashboardPercent(headline.verifyFirstPassRate.value!);
  final rework = headline.reworkRate.value == null ? '—' : dashboardPercent(headline.reworkRate.value!);
  return '${range.label}：完成 $done · 首次通过 $firstPass · 返工 $rework';
}

// ---- 狀態卡、成員條、四種團隊狀態、精簡清單與需求急迫度排序 ----

/// 概覽頂部狀態卡的四種團隊狀態。
enum OverviewTeamMode {
  /// 有人等你批准或卡住（狀態卡首行優先提示「N 项需要处理」）。
  attention,

  /// 整合驗證中（無待處理；狀態卡加一行「当前验证：…」，空閒成員不當警示）。
  verifying,

  /// 正常開發工作中（顯示批次進度與進行中任務）。
  working,

  /// 團隊空閒（無待處理、無進行中批次／任務、無活躍成員；不畫進度條、需要处理與进行中）。
  idle,
}

/// 成員條上的狀態分類與排序權重（等你批准 > 卡住或額度用完 > 工作中 > 空閒 > 休假或休眠）。
enum OverviewMemberTone {
  waitingApproval(0, '等待你批准'),
  stuckCritical(1, '异常'),
  stuckSoft(1, '提醒'),
  working(2, '工作中'),
  idle(3, '空闲'),
  away(4, '休假或休眠');

  const OverviewMemberTone(this.rank, this.defaultLabel);

  final int rank;
  final String defaultLabel;

  /// 同權重組內的次序：嚴重異常／額度用完排在非嚴重提醒之前。
  int get subRank => this == OverviewMemberTone.stuckSoft ? 1 : 0;
}

/// 狀態卡成員條的單一成員資料。
class OverviewMemberChip {
  const OverviewMemberChip({
    required this.sessionId,
    required this.displayName,
    required this.agent,
    required this.tone,
    required this.statusLabel,
    this.awayKind,
    this.isLeader = false,
  });

  final String sessionId;
  final String displayName;
  final String agent;
  final OverviewMemberTone tone;
  final String statusLabel;

  /// 非活躍狀態細分（`vacation`、`sleeping`、`ended`），其餘為 null。
  final String? awayKind;
  final bool isLeader;
}

/// 狀態卡成員條彙總：依急迫度排序，最多顯示 6 位，其餘收成 `+N`；活躍數與狀態列同一套算法。
class OverviewMemberStrip {
  const OverviewMemberStrip({this.items = const [], this.activeCount = 0, this.totalCount = 0});

  static const int maxVisible = 6;

  final List<OverviewMemberChip> items;
  final int activeCount;
  final int totalCount;

  List<OverviewMemberChip> get visible => items.length <= maxVisible ? items : items.sublist(0, maxVisible);

  int get overflow => math.max(0, items.length - maxVisible);

  bool get isEmpty => items.isEmpty;

  /// 狀態卡右側與狀態列一致的口徑（如「4/6 活跃」）。
  String get activeText => '$activeCount/$totalCount 活跃';

  /// 分頁列「成员」旁的人數（如「4/6」；無成員時為 null）。
  String? get tabCountText => totalCount > 0 ? '$activeCount/$totalCount' : null;
}

/// 整合驗證中的單行摘要（如「当前验证：后端测试 · 已运行 3 分钟」）。
class OverviewActiveVerify {
  const OverviewActiveVerify({required this.name, required this.running, required this.statusText});

  final String name;
  final bool running;
  final String statusText;

  String get lineText => name.isEmpty ? '当前验证：$statusText' : '当前验证：$name · $statusText';
}

/// 狀態卡完整彙總資料。
class OverviewStatusSummary {
  const OverviewStatusSummary({
    required this.mode,
    required this.memberStrip,
    required this.pendingCount,
    required this.hasWaitingApproval,
    required this.hasCriticalIssue,
    this.currentBatch,
    this.activeVerify,
    required this.headlineText,
    this.elapsedText,
  });

  final OverviewTeamMode mode;
  final OverviewMemberStrip memberStrip;
  final int pendingCount;

  /// 是否有「等你批准／回答」類待處理（決定是否可用琥珀色）。
  final bool hasWaitingApproval;

  /// 是否有嚴重異常（無等你批准時決定使用危險紅或灰色）。
  final bool hasCriticalIssue;
  final CurrentBatchOverview? currentBatch;
  final OverviewActiveVerify? activeVerify;

  /// 狀態卡主文字（當前批次標題、或「团队空闲 · 上次合入 …」）。
  final String headlineText;

  /// 當前批次的精簡已進行時長（如「已进行 1 天」）；移除了「开始于…」，該資訊移到展開詳情。
  final String? elapsedText;

  bool get showProgressBar => currentBatch != null && currentBatch!.batch.tasks.planned > 0;
}

/// 算成員條與分頁列「N/M 活跃」：優先用即時 [team] 並沿用 [teamActiveCount]，無 [team] 時退回 [dashboardMembers]。
OverviewMemberStrip overviewMemberStrip({
  TeamSummary? team,
  List<DashboardMember> dashboardMembers = const [],
  List<OpenTask> openTasks = const [],
  TeamPendingParts? pendingParts,
  CliState? Function(String sessionId)? memberCli,
}) {
  final waitingByTask = <String>{};
  final criticalStuckByTask = <String>{};
  final softStuckByTask = <String>{};
  for (final task in openTasks) {
    final assignee = task.assignee;
    if (assignee == null || assignee.isEmpty) continue;
    if (task.awaitingYou) waitingByTask.add(assignee);
    if (task.incidents.any((incident) => !incident.waiting && incident.critical)) {
      criticalStuckByTask.add(assignee);
    } else if (task.stuck || task.blocked) {
      softStuckByTask.add(assignee);
    }
  }
  final pendingMemberSessions = {
    if (pendingParts != null)
      for (final entry in pendingParts.members.entries)
        if (entry.value > 0) entry.key,
  };

  final entries = <({OverviewMemberChip chip, int order})>[];
  if (team != null && team.activeMembers.isNotEmpty) {
    final active = teamActiveCount(team);
    final members = team.activeMembers;
    for (var i = 0; i < members.length; i++) {
      final member = members[i];
      final sid = member.sessionId;
      final hasWaiting =
          member.isWaitingApproval ||
          member.pendingApprovals > 0 ||
          (member.attention?.isWaiting ?? false) ||
          waitingByTask.contains(sid) ||
          pendingMemberSessions.contains(sid);
      final hasCritical =
          member.isQuotaExhausted ||
          (member.attention != null && !member.attention!.isWaiting && member.attention!.isCritical) ||
          criticalStuckByTask.contains(sid);
      final hasSoftStuck =
          (member.attention != null && !member.attention!.isWaiting && !member.attention!.isCritical) ||
          member.isBlocked ||
          softStuckByTask.contains(sid);
      final isAway = member.isOnVacation || member.isSleeping || member.isEnded || member.status == 'ended';

      final OverviewMemberTone tone;
      final String statusLabel;
      String? awayKind;
      if (hasWaiting) {
        tone = OverviewMemberTone.waitingApproval;
        statusLabel = '等待你批准';
      } else if (hasCritical) {
        tone = OverviewMemberTone.stuckCritical;
        statusLabel = member.isQuotaExhausted
            ? '额度已用完'
            : (member.attention?.reason.isNotEmpty == true ? member.attention!.reason : '卡住');
      } else if (hasSoftStuck) {
        tone = OverviewMemberTone.stuckSoft;
        statusLabel = member.attention?.reason.isNotEmpty == true
            ? member.attention!.reason
            : (member.isBlocked ? '任务已暂停' : '提醒');
      } else if (isAway) {
        tone = OverviewMemberTone.away;
        if (member.isOnVacation) {
          awayKind = 'vacation';
          statusLabel = '休假中';
        } else if (member.isSleeping) {
          awayKind = 'sleeping';
          statusLabel = '休眠中';
        } else {
          awayKind = 'ended';
          statusLabel = '已结束';
        }
      } else if (member.isRunning) {
        tone = OverviewMemberTone.working;
        // 成員的 CLI 正在重新連線模型服務時寫第幾次（跟會話欄、成員表同一句）。
        statusLabel = retryText(memberCli?.call(sid)) ?? '工作中';
      } else {
        tone = OverviewMemberTone.idle;
        statusLabel = '空闲';
      }

      entries.add((
        chip: OverviewMemberChip(
          sessionId: sid,
          displayName: member.displayName.isNotEmpty ? member.displayName : '成员',
          agent: member.agent,
          tone: tone,
          statusLabel: statusLabel,
          awayKind: awayKind,
          isLeader: member.isLeadershipSeat,
        ),
        order: member.sortOrder * 1000 + i,
      ));
    }
    entries.sort((a, b) {
      final byRank = a.chip.tone.rank.compareTo(b.chip.tone.rank);
      if (byRank != 0) return byRank;
      final bySub = a.chip.tone.subRank.compareTo(b.chip.tone.subRank);
      if (bySub != 0) return bySub;
      return a.order.compareTo(b.order);
    });
    return OverviewMemberStrip(
      items: [for (final e in entries) e.chip],
      activeCount: active,
      totalCount: members.length,
    );
  }

  if (dashboardMembers.isEmpty) return const OverviewMemberStrip();

  var active = 0;
  for (var i = 0; i < dashboardMembers.length; i++) {
    final member = dashboardMembers[i];
    final sid = member.sessionId;
    final state = member.state;
    final onVacation = state.vacation != null;
    final isWorkingState = state.liveState == 'running' || state.liveState == 'waiting_approval';
    if (isWorkingState && !onVacation) active++;

    final att = state.attention;
    final hasWaiting =
        state.liveState == 'waiting_approval' ||
        (att != null && teamWaitingAttentionKinds.contains(att.kind)) ||
        waitingByTask.contains(sid) ||
        pendingMemberSessions.contains(sid);
    final hasCritical =
        (state.quota?.exhausted ?? false) ||
        (att != null &&
            !teamWaitingAttentionKinds.contains(att.kind) &&
            teamCriticalAttentionKinds.contains(att.kind)) ||
        criticalStuckByTask.contains(sid);
    final hasSoftStuck =
        (att != null &&
            !teamWaitingAttentionKinds.contains(att.kind) &&
            !teamCriticalAttentionKinds.contains(att.kind)) ||
        state.liveState == 'blocked' ||
        softStuckByTask.contains(sid);
    final isAway =
        onVacation || state.liveState == 'sleeping' || state.sleepingAt != null || state.liveState == 'ended';

    final OverviewMemberTone tone;
    final String statusLabel;
    String? awayKind;
    if (hasWaiting) {
      tone = OverviewMemberTone.waitingApproval;
      statusLabel = '等待你批准';
    } else if (hasCritical) {
      tone = OverviewMemberTone.stuckCritical;
      statusLabel = (state.quota?.exhausted ?? false)
          ? '额度已用完'
          : (att != null && att.reason.isNotEmpty ? att.reason : '卡住');
    } else if (hasSoftStuck) {
      tone = OverviewMemberTone.stuckSoft;
      statusLabel = att != null && att.reason.isNotEmpty ? att.reason : (state.liveState == 'blocked' ? '任务已暂停' : '提醒');
    } else if (isAway) {
      tone = OverviewMemberTone.away;
      if (onVacation) {
        awayKind = 'vacation';
        statusLabel = '休假中';
      } else if (state.liveState == 'sleeping' || state.sleepingAt != null) {
        awayKind = 'sleeping';
        statusLabel = '休眠中';
      } else {
        awayKind = 'ended';
        statusLabel = '已结束';
      }
    } else if (state.liveState == 'running') {
      tone = OverviewMemberTone.working;
      statusLabel = retryText(memberCli?.call(sid)) ?? '工作中';
    } else {
      tone = OverviewMemberTone.idle;
      statusLabel = '空闲';
    }

    entries.add((
      chip: OverviewMemberChip(
        sessionId: sid,
        displayName: member.displayName.isNotEmpty ? member.displayName : '成员',
        agent: member.agent,
        tone: tone,
        statusLabel: statusLabel,
        awayKind: awayKind,
        isLeader: member.isLeader,
      ),
      order: i,
    ));
  }
  entries.sort((a, b) {
    final byRank = a.chip.tone.rank.compareTo(b.chip.tone.rank);
    if (byRank != 0) return byRank;
    final bySub = a.chip.tone.subRank.compareTo(b.chip.tone.subRank);
    if (bySub != 0) return bySub;
    return a.order.compareTo(b.order);
  });
  return OverviewMemberStrip(
    items: [for (final e in entries) e.chip],
    activeCount: active,
    totalCount: dashboardMembers.length,
  );
}

/// 找出當前進行中或排隊中的驗證工作，供整合驗證中狀態卡多顯示一行「当前验证：…」。
OverviewActiveVerify? overviewActiveVerify({TeamSummary? team, TeamVerifyReport? verify, required int now}) {
  if (verify != null) {
    final running = [
      for (final job in verify.jobs)
        if (job.status == 'running') job,
    ];
    if (running.isNotEmpty) {
      running.sort((a, b) => (b.startedAt ?? b.queuedAt).compareTo(a.startedAt ?? a.queuedAt));
      final job = running.first;
      final start = job.startedAt ?? (job.queuedAt > 0 ? job.queuedAt : null);
      final elapsed = start == null ? '运行中' : '已运行 ${dashboardDuration(math.max(0, now - start))}';
      return OverviewActiveVerify(name: job.name, running: true, statusText: elapsed);
    }
    final queued = [
      for (final job in verify.jobs)
        if (job.status == 'queued') job,
    ];
    if (queued.isNotEmpty) {
      queued.sort((a, b) => a.queuedAt.compareTo(b.queuedAt));
      return OverviewActiveVerify(name: queued.first.name, running: false, statusText: '排队中');
    }
  }
  if (team != null) {
    final active = team.stats.verifyRunning + team.stats.verifyQueued;
    if (active > 0) {
      return OverviewActiveVerify(
        name: '',
        running: team.stats.verifyRunning > 0,
        statusText: team.stats.verifyRunning > 0 ? '$active 项运行中' : '$active 项排队中',
      );
    }
  }
  return null;
}

/// 團隊空閒時的標題文字：「团队空闲 · 上次合入 B6 · 3 天前」（沒有已合入批次時僅寫「团队空闲」）。
String overviewIdleHeadline(DashboardProgress progress, {required int now}) {
  final merged = [
    for (final batch in progress.batches)
      if (batch.status == 'merged') batch,
  ];
  if (merged.isEmpty) return '团队空闲';
  merged.sort((a, b) => (b.endedAt ?? b.startedAt ?? 0).compareTo(a.endedAt ?? a.startedAt ?? 0));
  final last = merged.first;
  final name = last.id.isNotEmpty ? last.id : last.title;
  final ago = last.endedAt != null && last.endedAt! > 0
      ? '${dashboardDuration(math.max(0, now - last.endedAt!))}前'
      : null;
  return ['团队空闲', if (name.isNotEmpty) '上次合入 $name', ?ago].join(' · ');
}

/// 統籌待處理中屬於「等你批准／回答」的項數：扣除看守的「統籌無法接收通知」（該項屬異常提醒，不用琥珀色）。
int overviewLeaderWaitingCount({TeamPendingParts? pendingParts, TeamSummary? team}) {
  final leader = pendingParts?.leader ?? 0;
  if (leader <= 0) return 0;
  final unavailable = team?.watchdog?.isLeaderUnavailable ?? false;
  return math.max(0, leader - (unavailable ? 1 : 0));
}

/// 是否確實存在「等你批准／回答」的待處理項目（琥珀色只用於此，不包含統籌無法接收通知或其他未歸類待處理）。
bool overviewHasWaitingApproval({required List<OpenTask> needs, TeamPendingParts? pendingParts, TeamSummary? team}) =>
    needs.any((task) => task.awaitingYou || task.incidents.any((incident) => incident.waiting)) ||
    (pendingParts?.members.values.any((count) => count > 0) ?? false) ||
    overviewLeaderWaitingCount(pendingParts: pendingParts, team: team) > 0;

/// 組裝概覽頂部狀態卡的完整資訊與團隊模式。
OverviewStatusSummary overviewStatusSummary({
  required DashboardProgress progress,
  required List<OpenTask> openTasks,
  required List<OpenTask> needs,
  required int pendingCount,
  TeamPendingParts? pendingParts,
  TeamSummary? team,
  List<DashboardMember> dashboardMembers = const [],
  TeamVerifyReport? verify,
  required int now,
  required int tz,
  CliState? Function(String sessionId)? memberCli,
}) {
  final currentBatch = dashboardCurrentBatch(progress, team: team, verify: verify, now: now, tz: tz);
  final activeVerify = overviewActiveVerify(team: team, verify: verify, now: now);
  final memberStrip = overviewMemberStrip(
    team: team,
    dashboardMembers: dashboardMembers,
    openTasks: openTasks,
    pendingParts: pendingParts,
    memberCli: memberCli,
  );
  final hasNeeds = pendingCount > 0 || needs.isNotEmpty;
  final hasWaitingApproval = overviewHasWaitingApproval(needs: needs, pendingParts: pendingParts, team: team);
  final hasCriticalIssue = needs.any(
    (task) => task.incidents.any((incident) => !incident.waiting && incident.critical),
  );
  final isVerifying = activeVerify != null || currentBatch?.phase == TeamBatchPhase.verifying;
  final isWorking = currentBatch != null || openTasks.isNotEmpty || memberStrip.activeCount > 0;

  final OverviewTeamMode mode;
  if (hasNeeds) {
    mode = OverviewTeamMode.attention;
  } else if (isVerifying) {
    mode = OverviewTeamMode.verifying;
  } else if (isWorking) {
    mode = OverviewTeamMode.working;
  } else {
    mode = OverviewTeamMode.idle;
  }

  final String headlineText;
  String? elapsedText;
  if (currentBatch != null) {
    headlineText = currentBatch.headerText;
    final started = currentBatch.batch.startedAt;
    if (started != null && started > 0) {
      elapsedText = '已进行 ${dashboardDuration(math.max(0, now - started))}';
    }
  } else if (mode == OverviewTeamMode.idle) {
    headlineText = overviewIdleHeadline(progress, now: now);
  } else if (activeVerify != null) {
    headlineText = '整合验证中';
  } else {
    headlineText = '开发中';
  }

  return OverviewStatusSummary(
    mode: mode,
    memberStrip: memberStrip,
    pendingCount: pendingCount,
    hasWaitingApproval: hasWaitingApproval,
    hasCriticalIssue: hasCriticalIssue,
    currentBatch: currentBatch,
    activeVerify: activeVerify,
    headlineText: headlineText,
    elapsedText: elapsedText,
  );
}

/// 「需要处理」單行原因的嚴重程度分類（對應配色：waiting=琥珀、critical=危險紅、soft/paused=中性灰）。
enum NeedsReasonKind { waiting, critical, soft, paused }

/// 「需要处理」單行右側呈現的最嚴重原因（其餘同任務事故收成 `+N`）。
class NeedsPrimaryReason {
  const NeedsPrimaryReason({
    required this.kind,
    required this.text,
    required this.extraCount,
    required this.allReasons,
  });

  final NeedsReasonKind kind;
  final String text;
  final int extraCount;
  final List<String> allReasons;

  String get displayText => extraCount > 0 ? '$text +$extraCount' : text;
}

/// 挑出單一任務在「需要处理」一行裡要顯示的最嚴重原因，其餘以 `+N` 計入，並保留全部原因文字供讀屏。
///
/// 優先序：嚴重事故 > 等待你批准 > 非嚴重事故 > 已暂停；同級按發生時間最早優先。
NeedsPrimaryReason needsTaskPrimaryReason(OpenTask task, {required int now}) {
  final candidates = <({NeedsReasonKind kind, int rank, int? since, String text})>[];
  for (final incident in task.incidents) {
    if (incident.waiting) {
      candidates.add((
        kind: NeedsReasonKind.waiting,
        rank: 1,
        since: incident.since,
        text: incident.reason.isNotEmpty ? incident.reason : '等待你批准',
      ));
    } else if (incident.critical) {
      candidates.add((
        kind: NeedsReasonKind.critical,
        rank: 0,
        since: incident.since,
        text: incident.reason.isNotEmpty ? incident.reason : '任务异常',
      ));
    } else {
      candidates.add((
        kind: NeedsReasonKind.soft,
        rank: 2,
        since: incident.since,
        text: incident.reason.isNotEmpty ? incident.reason : '需要关注',
      ));
    }
  }
  if (task.blocked) {
    candidates.add((kind: NeedsReasonKind.paused, rank: 3, since: task.blockedSince, text: '已暂停'));
  }
  if (task.showsApprovalLine) {
    candidates.add((
      kind: NeedsReasonKind.waiting,
      rank: 1,
      since: null,
      text: task.approvals > 1 ? '等待你批准 ${task.approvals} 项' : '等待你批准',
    ));
  }
  if (candidates.isEmpty) {
    return const NeedsPrimaryReason(kind: NeedsReasonKind.soft, text: '需要处理', extraCount: 0, allReasons: ['需要处理']);
  }
  candidates.sort((a, b) {
    final byRank = a.rank.compareTo(b.rank);
    if (byRank != 0) return byRank;
    // 不用 64 位元位移哨兵（網頁版只有 32 位元位移）：有發生時間的排在沒有時間的前面，都有時較早者在前。
    if (a.since == null && b.since == null) return 0;
    if (a.since == null) return 1;
    if (b.since == null) return -1;
    return a.since!.compareTo(b.since!);
  });
  final top = candidates.first;
  return NeedsPrimaryReason(
    kind: top.kind,
    text: top.text,
    extraCount: candidates.length - 1,
    allReasons: [for (final item in candidates) item.text],
  );
}

/// 「进行中」清單預設顯示上限：有「需要处理」時最多 3 項，否則最多 5 項。
int overviewRunningLimit({required bool hasNeeds}) => hasNeeds ? 3 : 5;

/// 「进行中」單項的第二行中性色文字：優先「当前：…」，無即時步驟時依是否送達寫「尚未送达」或「处理中」。
({String text, bool isStep}) overviewRunningSecondaryLine(OpenTask task, TeamSummary? team) {
  final step = openTaskCurrentStep(task, team);
  if (step != null) return (text: '当前：$step', isStep: true);
  if (task.delivered == null) return (text: '尚未送达', isStep: false);
  return (text: '处理中', isStep: false);
}

/// 「需求与批次」中單一需求分組（含推導出的狀態與是否嚴重卡住，供依急迫度排序與繪製一行摘要）。
class OverviewRequirementItem {
  const OverviewRequirementItem({
    required this.requirement,
    required this.batches,
    required this.status,
    required this.hasCriticalStuck,
  });

  final DashboardRequirement requirement;
  final List<DashboardBatch> batches;
  final RequirementTopicStatus status;
  final bool hasCriticalStuck;

  int get urgencyRank => switch (status) {
    RequirementTopicStatus.waitingApproval => 0,
    RequirementTopicStatus.stuck => hasCriticalStuck ? 1 : 2,
    RequirementTopicStatus.paused => 3,
    RequirementTopicStatus.inProgress => 4,
    RequirementTopicStatus.notStarted => 5,
    RequirementTopicStatus.done => 6,
    RequirementTopicStatus.cancelled => 7,
  };
}

/// 「需求与批次」概覽分組結果：開放需求（依急迫度排序）、進行中／整合中的跨需求批次、已完成項目與未歸類計數。
class OverviewRequirementsPlan {
  const OverviewRequirementsPlan({
    this.open = const [],
    this.crossOpenBatches = const [],
    this.completed = const [],
    this.crossCompletedBatches = const [],
    this.unclassified = const TaskCounts(),
  });

  final List<OverviewRequirementItem> open;
  final List<DashboardBatch> crossOpenBatches;
  final List<OverviewRequirementItem> completed;
  final List<DashboardBatch> crossCompletedBatches;
  final TaskCounts unclassified;

  int get completedCount => completed.length + crossCompletedBatches.length;

  bool get isEmpty => open.isEmpty && crossOpenBatches.isEmpty && completedCount == 0 && unclassified.total == 0;
}

/// 產出概覽「需求与批次」分組：開放需求依急迫度穩定排序（等待你批准 > 嚴重卡住 > 非嚴重卡住 > 已暫停 > 推進中 > 未開始），
/// 已完成／已取消歸入收合群組；跨需求批次依是否仍在進行拆分為獨立單行與已完成群組。
OverviewRequirementsPlan overviewRequirementsPlan(DashboardProgress progress, {required List<OpenTask> openTasks}) {
  final known = {for (final req in progress.requirements) req.id};
  final openEntries = <({OverviewRequirementItem item, int order})>[];
  final completed = <OverviewRequirementItem>[];

  for (var i = 0; i < progress.requirements.length; i++) {
    final req = progress.requirements[i];
    final batches = [
      for (final batch in progress.batches)
        if (batch.requirementId == req.id) batch,
    ];
    final status = requirementTopicStatus(req, batches: progress.batches, openTasks: openTasks);
    final hasCriticalStuck =
        status == RequirementTopicStatus.stuck &&
        openTasksForRequirement(
          req,
          progress.batches,
          openTasks,
        ).any((task) => task.incidents.any((incident) => !incident.waiting && incident.critical));
    final item = OverviewRequirementItem(
      requirement: req,
      batches: batches,
      status: status,
      hasCriticalStuck: hasCriticalStuck,
    );
    if (req.status == 'done' || req.status == 'cancelled') {
      completed.add(item);
    } else {
      openEntries.add((item: item, order: i));
    }
  }

  openEntries.sort((a, b) {
    final byUrgency = a.item.urgencyRank.compareTo(b.item.urgencyRank);
    if (byUrgency != 0) return byUrgency;
    return a.order.compareTo(b.order);
  });

  final crossOpen = <DashboardBatch>[];
  final crossCompleted = <DashboardBatch>[];
  for (final batch in progress.batches) {
    if (batch.requirementId != null && known.contains(batch.requirementId)) continue;
    if (batch.status == 'running' || batch.status == 'integrating') {
      crossOpen.add(batch);
    } else {
      crossCompleted.add(batch);
    }
  }
  crossOpen.sort((a, b) {
    final aInt = a.status == 'integrating';
    final bInt = b.status == 'integrating';
    if (aInt != bInt) return aInt ? -1 : 1;
    return (b.startedAt ?? 0).compareTo(a.startedAt ?? 0);
  });

  return OverviewRequirementsPlan(
    open: [for (final e in openEntries) e.item],
    crossOpenBatches: crossOpen,
    completed: completed,
    crossCompletedBatches: crossCompleted,
    unclassified: progress.unclassified,
  );
}
