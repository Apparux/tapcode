// 多 Agent 團隊協作的資料模型、模板編制、動態篩選與 @ 提及純函式（對應 server/src/teams.rs）。

import 'dart:math' as math;

import 'package:clock/clock.dart';

import '../api/api.dart' show ApiError;
import '../api/models.dart' show Approval, ApprovalQuestion, CliState, Session;
import '../cli/agy_auto_mode.dart' show AgyAutoStatus, agyDisplayMode;
import '../cli/index.dart' show StartOptions, cliOf, startArgs, startDefaults;
import '../cli/claude_options.dart' show claudeModeName;
import '../cli/codex_options.dart' show codexModeName;
import 'answered_wait.dart' show AnsweredWait;
import 'context_detail.dart' show ContextDetail, contextDetailFor;
import 'format.dart' show retryText;
import 'limits.dart' show Limit, Pace, StatusRing, sessionQuotaLimits, statusRing;
import 'member_color.dart' show memberColorIndicesOf;
import 'transcript.dart' show CliStatus, PlanLimit, effortLabels, modelLabel;
import 'team_pending.dart' show TeamPendingItem, teamMemberSessionWaitings;
import 'team_session.dart' show teamActiveCount;

T? _as<T>(Object? value) => value is T ? value : null;
int _int(Object? value) => value is num ? value.toInt() : 0;

/// 成員的一則助理回覆與時間（後端約定：`latestReply`、`progress` 都是 `{ text, at }`）。
class TeamMemberProgress {
  const TeamMemberProgress({required this.text, required this.at});

  factory TeamMemberProgress.fromJson(Map<String, dynamic> json) =>
      TeamMemberProgress(text: _as<String>(json['text']) ?? '', at: _int(json['at']));

  /// 助理回覆原文，可能含 Markdown；後端會截短（`latestReply` 是前 400 字，`progress` 最多 2000 字）。
  final String text;

  /// 回覆時間（毫秒）。
  final int at;

  @override
  bool operator ==(Object other) => other is TeamMemberProgress && other.text == text && other.at == at;

  @override
  int get hashCode => Object.hash(text, at);
}

/// 成員這一輪最近一次執行的命令或工具（後端約定：`activity: { kind, text, at }`）。
class TeamMemberActivity {
  const TeamMemberActivity({required this.kind, required this.text, required this.at, this.truncated = false});

  factory TeamMemberActivity.fromJson(Map<String, dynamic> json) => TeamMemberActivity(
    kind: _as<String>(json['kind']) ?? 'command',
    text: _as<String>(json['text']) ?? '',
    at: _int(json['at']),
    truncated: json['truncated'] == true,
  );

  /// `command`（命令的第一行）或 `tool`（工具名稱與目標）。
  final String kind;

  /// 完整的命令（可能多行）或工具與目標。
  final String text;
  final int at;

  /// 命令超過後端的防呆上限、只存了前面一段：頁面在後面提示進入會話看全文。
  final bool truncated;

  @override
  bool operator ==(Object other) =>
      other is TeamMemberActivity &&
      other.kind == kind &&
      other.text == text &&
      other.at == at &&
      other.truncated == truncated;

  @override
  int get hashCode => Object.hash(kind, text, at, truncated);
}

/// 成員的額度用完（後端約定：`quota: { exhausted, label, resetsAt? }`，`resetsAt` 是毫秒，可能沒有）。
class TeamMemberQuota {
  const TeamMemberQuota({required this.exhausted, required this.label, this.resetsAt});

  factory TeamMemberQuota.fromJson(Map<String, dynamic> json) => TeamMemberQuota(
    exhausted: json['exhausted'] == true,
    label: _as<String>(json['label']) ?? '',
    resetsAt: json['resetsAt'] is num ? (json['resetsAt'] as num).toInt() : null,
  );

  final bool exhausted;
  final String label;
  final int? resetsAt;

  @override
  bool operator ==(Object other) =>
      other is TeamMemberQuota && other.exhausted == exhausted && other.label == label && other.resetsAt == resetsAt;

  @override
  int get hashCode => Object.hash(exhausted, label, resetsAt);
}

/// 成員最近一次評價摘要（後端摘要 `members[].latestReview`，供使用者查看，不送給成員）。
class TeamMemberLatestReview {
  const TeamMemberLatestReview({
    required this.score,
    required this.comment,
    required this.createdAt,
    this.reviewerName,
    this.reviewerSessionId,
    this.commentOmitted = false,
  });

  factory TeamMemberLatestReview.fromJson(Map<String, dynamic> json) => TeamMemberLatestReview(
    score: _int(json['score']),
    comment: _as<String>(json['comment']) ?? '',
    commentOmitted: json['commentOmitted'] == true,
    createdAt: _int(json['createdAt']),
    reviewerName: _as<String>(json['reviewerName']),
    reviewerSessionId: _as<String>(json['reviewerSessionId']),
  );

  final int score;
  final String comment;

  /// 精簡摘要沒有帶評語（[comment] 是空的不代表沒寫）：要顯示時讀 `GET /teams/{id}/reviews`。
  final bool commentOmitted;
  final int createdAt;
  final String? reviewerName;
  final String? reviewerSessionId;

  @override
  bool operator ==(Object other) =>
      other is TeamMemberLatestReview &&
      other.score == score &&
      other.comment == comment &&
      other.commentOmitted == commentOmitted &&
      other.createdAt == createdAt &&
      other.reviewerName == reviewerName &&
      other.reviewerSessionId == reviewerSessionId;

  @override
  int get hashCode => Object.hash(score, comment, commentOmitted, createdAt, reviewerName, reviewerSessionId);
}

/// 單筆歷次評價（對應 `GET /teams/{id}/reviews`）。
class TeamMemberReview {
  const TeamMemberReview({
    required this.id,
    required this.teamId,
    required this.memberSessionId,
    required this.reviewerSessionId,
    required this.score,
    required this.comment,
    required this.createdAt,
    this.reviewerName,
    this.targetRole = 'member',
    this.termId,
    this.requestId,
  });

  factory TeamMemberReview.fromJson(Map<String, dynamic> json) => TeamMemberReview(
    id: _as<String>(json['id']) ?? '',
    teamId: _as<String>(json['teamId']) ?? '',
    memberSessionId: _as<String>(json['memberSessionId']) ?? '',
    reviewerSessionId: _as<String>(json['reviewerSessionId']) ?? '',
    reviewerName: _as<String>(json['reviewerName']),
    targetRole: _as<String>(json['targetRole']) ?? 'member',
    termId: _as<String>(json['termId']),
    score: _int(json['score']),
    comment: _as<String>(json['comment']) ?? '',
    createdAt: _int(json['createdAt']),
    requestId: _as<String>(json['requestId']),
  );

  final String id;
  final String teamId;
  final String memberSessionId;
  final String reviewerSessionId;
  final String? reviewerName;
  final String targetRole;
  final String? termId;
  final int score;
  final String comment;
  final int createdAt;
  final String? requestId;

  @override
  bool operator ==(Object other) =>
      other is TeamMemberReview &&
      other.id == id &&
      other.teamId == teamId &&
      other.memberSessionId == memberSessionId &&
      other.reviewerSessionId == reviewerSessionId &&
      other.reviewerName == reviewerName &&
      other.targetRole == targetRole &&
      other.termId == termId &&
      other.score == score &&
      other.comment == comment &&
      other.createdAt == createdAt &&
      other.requestId == requestId;

  @override
  int get hashCode => Object.hash(
    id,
    teamId,
    memberSessionId,
    reviewerSessionId,
    reviewerName,
    targetRole,
    termId,
    score,
    comment,
    createdAt,
    requestId,
  );
}

/// 可被一般成員單獨評價的統籌席位（對應 `TeamSummary.reviewableLeaders`）。
class TeamReviewableLeader {
  const TeamReviewableLeader({
    required this.sessionId,
    required this.displayName,
    required this.role,
    this.termId,
    this.activeDuty = false,
    this.endedAt,
  });

  factory TeamReviewableLeader.fromJson(Map<String, dynamic> json) => TeamReviewableLeader(
    sessionId: _as<String>(json['sessionId']) ?? '',
    displayName: _as<String>(json['displayName']) ?? '',
    role: _as<String>(json['role']) ?? 'leader',
    termId: _as<String>(json['termId']),
    activeDuty: json['activeDuty'] == true,
    endedAt: json['endedAt'] is num ? (json['endedAt'] as num).toInt() : null,
  );

  final String sessionId;
  final String displayName;
  final String role;
  final String? termId;
  final bool activeDuty;
  final int? endedAt;

  bool get isPrimary => role == 'leader';
  bool get isActing => role == 'acting_leader';

  @override
  bool operator ==(Object other) =>
      other is TeamReviewableLeader &&
      other.sessionId == sessionId &&
      other.displayName == displayName &&
      other.role == role &&
      other.termId == termId &&
      other.activeDuty == activeDuty &&
      other.endedAt == endedAt;

  @override
  int get hashCode => Object.hash(sessionId, displayName, role, termId, activeDuty, endedAt);
}

/// 一般成員尚未完成的「评价统筹」請求（對應 `TeamMember.pendingLeaderReviews`）。
class TeamPendingLeaderReview {
  const TeamPendingLeaderReview({
    required this.targetSessionId,
    required this.targetName,
    required this.targetRole,
    required this.requestId,
    required this.requestedAt,
    this.termId,
  });

  factory TeamPendingLeaderReview.fromJson(Map<String, dynamic> json) => TeamPendingLeaderReview(
    targetSessionId: _as<String>(json['targetSessionId']) ?? '',
    targetName: _as<String>(json['targetName']) ?? '',
    targetRole: _as<String>(json['targetRole']) ?? 'leader',
    termId: _as<String>(json['termId']),
    requestId: _as<String>(json['requestId']) ?? '',
    requestedAt: _int(json['requestedAt']),
  );

  final String targetSessionId;
  final String targetName;
  final String targetRole;
  final String? termId;
  final String requestId;
  final int requestedAt;

  @override
  bool operator ==(Object other) =>
      other is TeamPendingLeaderReview &&
      other.targetSessionId == targetSessionId &&
      other.targetName == targetName &&
      other.targetRole == targetRole &&
      other.termId == termId &&
      other.requestId == requestId &&
      other.requestedAt == requestedAt;

  @override
  int get hashCode => Object.hash(targetSessionId, targetName, targetRole, termId, requestId, requestedAt);
}

/// 發起成員單獨評價統籌的回應（對應 `POST /teams/{id}/reviews/request-leader`）。
class TeamLeaderReviewRequestResult {
  const TeamLeaderReviewRequestResult({
    required this.reviewerSessionId,
    required this.targetSessionId,
    required this.targetRole,
    required this.targetName,
    required this.requestId,
    required this.requestedAt,
    this.termId,
  });

  factory TeamLeaderReviewRequestResult.fromJson(Map<String, dynamic> json) => TeamLeaderReviewRequestResult(
    reviewerSessionId: _as<String>(json['reviewerSessionId']) ?? '',
    targetSessionId: _as<String>(json['targetSessionId']) ?? '',
    targetRole: _as<String>(json['targetRole']) ?? 'leader',
    termId: _as<String>(json['termId']),
    targetName: _as<String>(json['targetName']) ?? '',
    requestId: _as<String>(json['requestId']) ?? '',
    requestedAt: _int(json['requestedAt']),
  );

  final String reviewerSessionId;
  final String targetSessionId;
  final String targetRole;
  final String? termId;
  final String targetName;
  final String requestId;
  final int requestedAt;
}

/// 評價後的私人反思訪談紀錄（對應 `GET /teams/{id}/reviews` 的 `interviews` 與 `POST /teams/{id}/reviews/interview`）。
class TeamReviewInterview {
  const TeamReviewInterview({
    required this.id,
    required this.targetSessionId,
    required this.targetRole,
    required this.reviewIds,
    required this.status,
    required this.createdAt,
    this.question,
    this.replyText,
    this.repliedAt,
  });

  factory TeamReviewInterview.fromJson(Map<String, dynamic> json) => TeamReviewInterview(
    id: _as<String>(json['id']) ?? '',
    targetSessionId: _as<String>(json['targetSessionId']) ?? '',
    targetRole: _as<String>(json['targetRole']) ?? 'member',
    reviewIds: [
      for (final item in json['reviewIds'] as List? ?? const [])
        if (item is String && item.isNotEmpty) item,
    ],
    question: _as<String>(json['question']),
    status: _as<String>(json['status']) ?? 'pending',
    replyText: _as<String>(json['replyText']),
    createdAt: _int(json['createdAt']),
    repliedAt: json['repliedAt'] is num ? (json['repliedAt'] as num).toInt() : null,
  );

  final String id;
  final String targetSessionId;
  final String targetRole;
  final List<String> reviewIds;
  final String? question;
  final String status;
  final String? replyText;
  final int createdAt;
  final int? repliedAt;

  bool get isPending => status == 'pending';
  bool get isReplied => status == 'replied';

  @override
  bool operator ==(Object other) =>
      other is TeamReviewInterview &&
      other.id == id &&
      other.targetSessionId == targetSessionId &&
      other.targetRole == targetRole &&
      _sameStrings(other.reviewIds, reviewIds) &&
      other.question == question &&
      other.status == status &&
      other.replyText == replyText &&
      other.createdAt == createdAt &&
      other.repliedAt == repliedAt;

  @override
  int get hashCode => Object.hash(
    id,
    targetSessionId,
    targetRole,
    Object.hashAll(reviewIds),
    question,
    status,
    replyText,
    createdAt,
    repliedAt,
  );
}

/// 單一角色的工作評價與反思訪談清單（對應 `GET /teams/{id}/reviews?member=<sid>`）。
class TeamMemberReviewHistory {
  const TeamMemberReviewHistory({this.reviews = const [], this.interviews = const []});

  factory TeamMemberReviewHistory.fromJson(Map<String, dynamic> json) => TeamMemberReviewHistory(
    reviews: [
      for (final raw in json['reviews'] as List? ?? const [])
        if (raw is Map) TeamMemberReview.fromJson(raw.cast<String, dynamic>()),
    ],
    interviews: [
      for (final raw in json['interviews'] as List? ?? const [])
        if (raw is Map) TeamReviewInterview.fromJson(raw.cast<String, dynamic>()),
    ],
  );

  final List<TeamMemberReview> reviews;
  final List<TeamReviewInterview> interviews;
}

/// 請求統籌評價成員的回應（對應 `POST /teams/{id}/reviews/request`）。
class TeamReviewRequestResult {
  const TeamReviewRequestResult({this.requestId, this.requestedMembers = const [], this.pendingMembers = const []});

  factory TeamReviewRequestResult.fromJson(Map<String, dynamic> json) => TeamReviewRequestResult(
    requestId: _as<String>(json['requestId']),
    requestedMembers: [
      for (final item in json['requestedMembers'] as List? ?? const [])
        if (item is String && item.isNotEmpty) item,
    ],
    pendingMembers: [
      for (final item in json['pendingMembers'] as List? ?? const [])
        if (item is String && item.isNotEmpty) item,
    ],
  );

  final String? requestId;
  final List<String> requestedMembers;
  final List<String> pendingMembers;
}

/// 成員休假狀態（`since` 為開始休假的 UTC 毫秒，`until` 為回歸 UTC 毫秒或 null 表示手動銷假）。
class TeamMemberVacation {
  const TeamMemberVacation({required this.since, this.until});

  factory TeamMemberVacation.fromJson(Map<String, dynamic> json) => TeamMemberVacation(
    since: _int(json['since']),
    until: json['until'] is num ? (json['until'] as num).toInt() : null,
  );

  final int since;
  final int? until;

  @override
  bool operator ==(Object other) => other is TeamMemberVacation && other.since == since && other.until == until;

  @override
  int get hashCode => Object.hash(since, until);
}

/// 團隊看守已知的可執行動作（契約第六節 `Action`；未知動作不顯示按鈕）。
const knownWatchdogActions = <String>{'viewLastReply', 'resend', 'remind', 'reassign', 'viewApproval'};

/// 嚴重阻斷或退出的看守事故種類（危險紅）；團隊頁的 [TeamAttention.isCritical] 與面板的事故（logic/team_dashboard.dart）共用。
const teamCriticalAttentionKinds = {'roundLimit', 'exited', 'sendFailed', 'noConclusion', 'sleeping'};

/// 等你批准或回答的看守事故種類（琥珀，算「等你」不算卡住）。面板的事故與成員狀態共用。
const teamWaitingAttentionKinds = {'awaitingApproval', 'awaitingAnswer'};

/// 任務或成員目前的看守異常摘要（契約第六節 `Attention`，無異常時為 null）。
class TeamAttention {
  const TeamAttention({
    required this.id,
    required this.taskId,
    required this.attemptId,
    required this.kind,
    required this.since,
    this.sessionId,
    this.lastProgressAt,
    this.evidenceLevel = 'unknown',
    this.deliveryState = 'none',
    this.reason = '',
    this.actions = const [],
    this.approvalId,
    this.replyKey,
  });

  factory TeamAttention.fromJson(Map<String, dynamic> json) => TeamAttention(
    id: _as<String>(json['id']) ?? '',
    taskId: _as<String>(json['taskId']) ?? '',
    attemptId: _as<String>(json['attemptId']) ?? '',
    sessionId: _as<String>(json['sessionId']),
    kind: _as<String>(json['kind']) ?? 'unknown',
    since: _int(json['since']),
    lastProgressAt: json['lastProgressAt'] is num ? (json['lastProgressAt'] as num).toInt() : null,
    evidenceLevel: _as<String>(json['evidenceLevel']) ?? 'unknown',
    deliveryState: _as<String>(json['deliveryState']) ?? 'none',
    reason: _as<String>(json['reason']) ?? '',
    actions: [
      for (final raw in json['actions'] as List? ?? const [])
        if (raw is String && raw.isNotEmpty) raw,
    ],
    approvalId: _as<String>(json['approvalId']),
    replyKey: _as<String>(json['replyKey']),
  );

  /// 事故唯一識別碼（即 `incidentId`）。
  final String id;
  final String taskId;
  final String attemptId;
  final String? sessionId;
  final String kind;
  final int since;
  final int? lastProgressAt;
  final String evidenceLevel;
  final String deliveryState;
  final String reason;
  final List<String> actions;
  final String? approvalId;
  final String? replyKey;

  /// 過濾掉未知枚舉後的前端可呈現動作清單。
  List<String> get executableActions => [
    for (final action in actions)
      if (knownWatchdogActions.contains(action)) action,
  ];

  /// 是否屬嚴重阻斷或退出事故（顯示危險紅，其餘提醒類顯示琥珀色）。
  bool get isCritical => teamCriticalAttentionKinds.contains(kind);

  /// 等你批准或回答（琥珀）。
  bool get isWaiting => teamWaitingAttentionKinds.contains(kind);

  Map<String, dynamic> toJson() => {
    'id': id,
    'taskId': taskId,
    'attemptId': attemptId,
    'sessionId': ?sessionId,
    'kind': kind,
    'since': since,
    'lastProgressAt': ?lastProgressAt,
    'evidenceLevel': evidenceLevel,
    'deliveryState': deliveryState,
    'reason': reason,
    'actions': actions,
    'approvalId': ?approvalId,
    'replyKey': ?replyKey,
  };

  @override
  bool operator ==(Object other) =>
      other is TeamAttention &&
      other.id == id &&
      other.taskId == taskId &&
      other.attemptId == attemptId &&
      other.sessionId == sessionId &&
      other.kind == kind &&
      other.since == since &&
      other.lastProgressAt == lastProgressAt &&
      other.evidenceLevel == evidenceLevel &&
      other.deliveryState == deliveryState &&
      other.reason == reason &&
      _sameStrings(other.actions, actions) &&
      other.approvalId == approvalId &&
      other.replyKey == replyKey;

  @override
  int get hashCode => Object.hash(
    id,
    taskId,
    attemptId,
    sessionId,
    kind,
    since,
    lastProgressAt,
    evidenceLevel,
    deliveryState,
    reason,
    Object.hashAll(actions),
    approvalId,
    replyKey,
  );
}

/// 單一任務已送達統籌的驗收輪數資訊（契約第六節 `noticeRounds`）。
class TeamTaskNoticeRounds {
  const TeamTaskNoticeRounds({required this.used, this.limit = 3, this.cycleId = '', this.pausedByLimit = false});

  factory TeamTaskNoticeRounds.fromJson(Map<String, dynamic> json) => TeamTaskNoticeRounds(
    used: _int(json['used']),
    limit: json['limit'] is num ? (json['limit'] as num).toInt() : 3,
    cycleId: _as<String>(json['cycleId']) ?? '',
    pausedByLimit: json['pausedByLimit'] == true,
  );

  final int used;
  final int limit;
  final String cycleId;
  final bool pausedByLimit;

  @override
  bool operator ==(Object other) =>
      other is TeamTaskNoticeRounds &&
      other.used == used &&
      other.limit == limit &&
      other.cycleId == cycleId &&
      other.pausedByLimit == pausedByLimit;

  @override
  int get hashCode => Object.hash(used, limit, cycleId, pausedByLimit);
}

/// 團隊級看守與統籌通知投遞摘要（契約第六節 `watchdog`）。
class TeamWatchdogSummary {
  const TeamWatchdogSummary({this.pendingLeaderNotices = 0, this.oldestPendingAt, this.leaderBlockReason});

  factory TeamWatchdogSummary.fromJson(Map<String, dynamic> json) => TeamWatchdogSummary(
    pendingLeaderNotices: _int(json['pendingLeaderNotices']),
    oldestPendingAt: json['oldestPendingAt'] is num ? (json['oldestPendingAt'] as num).toInt() : null,
    leaderBlockReason: _as<String>(json['leaderBlockReason']),
  );

  final int pendingLeaderNotices;
  final int? oldestPendingAt;
  final String? leaderBlockReason;

  /// 統籌無法接收通知（離線、未設定或隊首失敗，且確有待送通知暫存）：計入使用者可見待處理。
  /// 休眠中的統籌由後端自動喚醒一次（契約第三節第 4、6 點），不算入無法接收。
  bool get isLeaderUnavailable {
    if (pendingLeaderNotices <= 0) return false;
    final reason = leaderBlockReason;
    return reason == 'offline' || reason == 'missing' || reason == 'queueFailed';
  }

  @override
  bool operator ==(Object other) =>
      other is TeamWatchdogSummary &&
      other.pendingLeaderNotices == pendingLeaderNotices &&
      other.oldestPendingAt == oldestPendingAt &&
      other.leaderBlockReason == leaderBlockReason;

  @override
  int get hashCode => Object.hash(pendingLeaderNotices, oldestPendingAt, leaderBlockReason);
}

/// `GET /teams/{id}/tasks/{taskId}/watchdog/last-reply` 回應。
class TeamWatchdogLastReply {
  const TeamWatchdogLastReply({
    required this.taskId,
    required this.attemptId,
    required this.sessionId,
    required this.replyKey,
    required this.at,
    required this.text,
    this.truncated = false,
  });

  factory TeamWatchdogLastReply.fromJson(Map<String, dynamic> json) => TeamWatchdogLastReply(
    taskId: _as<String>(json['taskId']) ?? '',
    attemptId: _as<String>(json['attemptId']) ?? '',
    sessionId: _as<String>(json['sessionId']) ?? '',
    replyKey: _as<String>(json['replyKey']) ?? '',
    at: _int(json['at']),
    text: _as<String>(json['text']) ?? '',
    truncated: json['truncated'] == true,
  );

  final String taskId;
  final String attemptId;
  final String sessionId;
  final String replyKey;
  final int at;
  final String text;
  final bool truncated;
}

/// 臨時統籌席位摘要。
class TeamActingLeader {
  const TeamActingLeader({
    required this.sessionId,
    required this.displayName,
    required this.agent,
    required this.termId,
  });

  factory TeamActingLeader.fromJson(Map<String, dynamic> json) => TeamActingLeader(
    sessionId: _as<String>(json['sessionId']) ?? '',
    displayName: _as<String>(json['displayName']) ?? '',
    agent: _as<String>(json['agent']) ?? 'claude',
    termId: _as<String>(json['termId']) ?? '',
  );

  final String sessionId;
  final String displayName;
  final String agent;
  final String termId;

  @override
  bool operator ==(Object other) =>
      other is TeamActingLeader &&
      other.sessionId == sessionId &&
      other.displayName == displayName &&
      other.agent == agent &&
      other.termId == termId;

  @override
  int get hashCode => Object.hash(sessionId, displayName, agent, termId);
}

/// 統籌休假任期摘要。
class TeamLeaderVacation {
  const TeamLeaderVacation({
    required this.id,
    required this.phase,
    required this.revision,
    this.since,
    this.until,
    this.deputySessionId,
    this.handoffRevision = 0,
    this.startRequestId,
    this.handoffStage,
  });

  factory TeamLeaderVacation.fromJson(Map<String, dynamic> json) => TeamLeaderVacation(
    id: _as<String>(json['id']) ?? _as<String>(json['termId']) ?? '',
    phase: _as<String>(json['phase']) ?? 'active',
    revision: _int(json['revision']),
    since: json['since'] is num ? (json['since'] as num).toInt() : null,
    until: json['until'] is num ? (json['until'] as num).toInt() : null,
    deputySessionId: _as<String>(json['deputySessionId']),
    handoffRevision: _int(json['handoffRevision']),
    startRequestId: _as<String>(json['startRequestId']),
    handoffStage: _as<String>(json['handoffStage']),
  );

  final String id;

  /// `handingOver`、`active`、`returning`。
  final String phase;
  final int revision;

  /// 休假生效時間（UTC 毫秒；`handingOver` 尚未提交前可為 null）。
  final int? since;

  /// 預期回歸時間（UTC 毫秒；null 表示手動銷假）。
  final int? until;
  final String? deputySessionId;
  final int handoffRevision;

  /// 建立此任期的 `POST L` 請求編號（供開始休假收到 409 時精準對帳）。
  final String? startRequestId;

  /// 交接包推進階段：`preparing`、`ready`、`queued`、`delivered`（舊資料為 null）。
  final String? handoffStage;

  bool get isHandingOver => phase == 'handingOver';
  bool get isActive => phase == 'active';
  bool get isReturning => phase == 'returning';
  bool get isTransitioning => isHandingOver || isReturning;

  /// 交接包是否已建包完成（含已入列、末段已送達），此時詳情中的 `handoff` 應可讀取。
  bool get isHandoffReadyOrLater => handoffStage == 'ready' || handoffStage == 'queued' || handoffStage == 'delivered';

  @override
  bool operator ==(Object other) =>
      other is TeamLeaderVacation &&
      other.id == id &&
      other.phase == phase &&
      other.revision == revision &&
      other.since == since &&
      other.until == until &&
      other.deputySessionId == deputySessionId &&
      other.handoffRevision == handoffRevision &&
      other.startRequestId == startRequestId &&
      other.handoffStage == handoffStage;

  @override
  int get hashCode =>
      Object.hash(id, phase, revision, since, until, deputySessionId, handoffRevision, startRequestId, handoffStage);
}

/// 統籌交接說明草稿（摘要與 `GET/PUT L/drafts/current` 共用；摘要不含 [text]）。
class TeamLeaderHandoffDraft {
  const TeamLeaderHandoffDraft({
    required this.id,
    required this.direction,
    required this.state,
    required this.revision,
    this.updatedAt = 0,
    this.error,
    this.text,
  });

  factory TeamLeaderHandoffDraft.fromJson(Map<String, dynamic> json) => TeamLeaderHandoffDraft(
    id: _as<String>(json['id']) ?? _as<String>(json['draftId']) ?? '',
    direction: _as<String>(json['direction']) ?? 'outbound',
    state: _as<String>(json['state']) ?? 'ready',
    revision: _int(json['revision']),
    updatedAt: _int(json['updatedAt']),
    error: _as<String>(json['error']),
    text: _as<String>(json['text']),
  );

  final String id;

  /// `outbound`（去程：原統籌→臨時統籌）或 `inbound`（回程：臨時統籌→原統籌）。
  final String direction;

  /// `writing`、`ready`、`failed`。
  final String state;
  final int revision;
  final int updatedAt;
  final String? error;
  final String? text;

  bool get isWriting => state == 'writing';
  bool get isReady => state == 'ready';
  bool get isFailed => state == 'failed';
  bool get isOutbound => direction == 'outbound';
  bool get isInbound => direction == 'inbound';

  @override
  bool operator ==(Object other) =>
      other is TeamLeaderHandoffDraft &&
      other.id == id &&
      other.direction == direction &&
      other.state == state &&
      other.revision == revision &&
      other.updatedAt == updatedAt &&
      other.error == error &&
      other.text == text;

  @override
  int get hashCode => Object.hash(id, direction, state, revision, updatedAt, error, text);
}

/// 統籌交接忙碌阻擋項（409 `leader_busy` 的 `blockers[]` 與 `lastResult.blockers[]`）。
class TeamLeaderBlocker {
  const TeamLeaderBlocker({required this.code, this.sessionId, required this.text});

  factory TeamLeaderBlocker.fromJson(Map<String, dynamic> json) => TeamLeaderBlocker(
    code: _as<String>(json['code']) ?? 'unknown',
    sessionId: _as<String>(json['sessionId']),
    text: _as<String>(json['text']) ?? '',
  );

  final String code;
  final String? sessionId;
  final String text;

  @override
  bool operator ==(Object other) =>
      other is TeamLeaderBlocker && other.code == code && other.sessionId == sessionId && other.text == text;

  @override
  int get hashCode => Object.hash(code, sessionId, text);
}

/// 任期最近一次失敗或到期拒絕結果（`GET L/{termId}` 的 `lastResult`）。
class TeamLeaderLastResult {
  const TeamLeaderLastResult({required this.code, required this.error, this.blockers = const [], this.at = 0});

  factory TeamLeaderLastResult.fromJson(Map<String, dynamic> json) {
    final rawBlockers = json['blockers'];
    return TeamLeaderLastResult(
      code: _as<String>(json['code']) ?? '',
      error: _as<String>(json['error']) ?? '',
      blockers: [
        if (rawBlockers is List)
          for (final raw in rawBlockers)
            if (raw is Map) TeamLeaderBlocker.fromJson(raw.cast<String, dynamic>()),
      ],
      at: _int(json['at']),
    );
  }

  final String code;
  final String error;
  final List<TeamLeaderBlocker> blockers;
  final int at;

  @override
  bool operator ==(Object other) =>
      other is TeamLeaderLastResult &&
      other.code == code &&
      other.error == error &&
      other.at == at &&
      _sameBlockers(other.blockers, blockers);

  @override
  int get hashCode => Object.hash(code, error, at, Object.hashAll(blockers));
}

bool _sameBlockers(List<TeamLeaderBlocker> a, List<TeamLeaderBlocker> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 由紀錄外掛唯讀取得的最近壓縮摘要（`GET L/{termId}` 的 `handoff.compactSummary`）。
class TeamCompactSummary {
  const TeamCompactSummary({
    required this.status,
    this.text,
    this.at,
    this.uncoveredTurns,
    this.countExact = false,
    this.truncated = false,
  });

  factory TeamCompactSummary.fromJson(Map<String, dynamic> json) => TeamCompactSummary(
    status: _as<String>(json['status']) ?? 'notFound',
    text: _as<String>(json['text']),
    at: json['at'] is num ? (json['at'] as num).toInt() : null,
    uncoveredTurns: json['uncoveredTurns'] is num ? (json['uncoveredTurns'] as num).toInt() : null,
    countExact: json['countExact'] == true,
    truncated: json['truncated'] == true,
  );

  /// `available`、`notFound`、`unsupported`、`unreadable`。
  final String status;
  final String? text;

  /// 摘要事件自己的 UTC 毫秒時間；無資料為 null。
  final int? at;

  /// 摘要之後尚未包含的使用者輪數；無法計數時為 null。
  final int? uncoveredTurns;
  final bool countExact;
  final bool truncated;

  bool get isAvailable => status == 'available';
}

/// 交接包自動清單單筆項目（對照第 7 節 `{category, id, text}`，同時向後相容舊欄位）。
class TeamHandoffItem {
  const TeamHandoffItem({
    this.category = '',
    this.id = '',
    this.text = '',
    this.kind = '',
    this.title = '',
    this.code,
    this.status,
    this.detail,
    this.raw = const {},
  });

  factory TeamHandoffItem.fromJson(Map<String, dynamic> json) {
    final category = _as<String>(json['category']) ?? _as<String>(json['kind']) ?? '';
    final id = _as<String>(json['id']) ?? _as<String>(json['code']) ?? _as<String>(json['taskCode']) ?? '';
    final text = _as<String>(json['text']) ?? _as<String>(json['title']) ?? _as<String>(json['summary']) ?? '';
    return TeamHandoffItem(
      category: category,
      id: id,
      text: text,
      kind: _as<String>(json['kind']) ?? category,
      code: _as<String>(json['code']) ?? _as<String>(json['taskCode']) ?? (id.isNotEmpty ? id : null),
      title: _as<String>(json['title']) ?? _as<String>(json['summary']) ?? text,
      status: _as<String>(json['status']),
      detail: _as<String>(json['detail']) ?? _as<String>(json['assignee']) ?? _as<String>(json['member']),
      raw: json,
    );
  }

  /// 分類名稱（第 7 節契約欄位 `category`）。
  final String category;

  /// 完整識別碼（第 7 節契約欄位 `id`）。
  final String id;

  /// 可直接顯示的完整文字（第 7 節契約欄位 `text`）。
  final String text;

  final String kind;
  final String title;
  final String? code;
  final String? status;
  final String? detail;
  final Map<String, dynamic> raw;

  String get displayText => text.isNotEmpty ? text : (title.isNotEmpty ? title : category);
  String? get displayId => id.isNotEmpty ? id : code;
}

/// 交接包內容（`GET L/{termId}` 的 `handoff`）。
class TeamHandoffPackage {
  const TeamHandoffPackage({
    required this.direction,
    required this.revision,
    this.asOfSeq = 0,
    this.note,
    this.items = const [],
    this.totalItems,
    this.nextCursor,
    this.deltaNextCursor,
    this.compactSummary,
  });

  factory TeamHandoffPackage.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'];
    return TeamHandoffPackage(
      direction: _as<String>(json['direction']) ?? 'outbound',
      revision: _int(json['revision']),
      asOfSeq: _int(json['asOfSeq']),
      note: _as<String>(json['note']),
      items: [
        if (rawItems is List)
          for (final raw in rawItems)
            if (raw is Map)
              TeamHandoffItem.fromJson(raw.cast<String, dynamic>())
            else if (raw is String && raw.trim().isNotEmpty)
              TeamHandoffItem(category: 'item', text: raw.trim()),
      ],
      totalItems: json['totalItems'] is num ? (json['totalItems'] as num).toInt() : null,
      nextCursor: _as<String>(json['nextCursor']),
      deltaNextCursor: _as<String>(json['deltaNextCursor']),
      compactSummary: json['compactSummary'] is Map
          ? TeamCompactSummary.fromJson((json['compactSummary'] as Map).cast<String, dynamic>())
          : null,
    );
  }

  final String direction;
  final int revision;
  final int asOfSeq;
  final String? note;
  final List<TeamHandoffItem> items;

  /// 完整快照清單總數（非本頁筆數；舊資料未給時為 null）。
  final int? totalItems;
  final String? nextCursor;

  /// 快照後增量分頁游標（不計入 [totalItems]）。
  final String? deltaNextCursor;
  final TeamCompactSummary? compactSummary;

  /// 介面呈現用的快照總數（有 `totalItems` 時一律以快照總數為準）。
  int get resolvedTotalItems => totalItems ?? items.length;
}

/// `GET /api/v1/teams/{id}/leader-leave/{termId}` 回應。
class TeamLeaderTermDetail {
  const TeamLeaderTermDetail({
    required this.termId,
    required this.phase,
    required this.revision,
    this.leadershipEpoch = 0,
    this.since,
    this.until,
    this.endedAt,
    this.handoffRevision,
    this.startRequestId,
    this.primarySessionId,
    this.deputySessionId,
    this.effectiveLeaderSessionId,
    this.handoff,
    this.lastResult,
  });

  factory TeamLeaderTermDetail.fromJson(Map<String, dynamic> json) {
    final nested = json['term'] is Map
        ? (json['term'] as Map).cast<String, dynamic>()
        : (json['leaderVacation'] is Map ? (json['leaderVacation'] as Map).cast<String, dynamic>() : null);
    final src = nested ?? json;
    return TeamLeaderTermDetail(
      termId: _as<String>(json['termId']) ?? _as<String>(src['id']) ?? _as<String>(src['termId']) ?? '',
      phase: _as<String>(json['phase']) ?? _as<String>(src['phase']) ?? 'active',
      revision: json['revision'] is num ? (json['revision'] as num).toInt() : _int(src['revision']),
      leadershipEpoch: _int(json['leadershipEpoch']),
      since: (json['since'] ?? src['since']) is num ? ((json['since'] ?? src['since']) as num).toInt() : null,
      until: (json['until'] ?? src['until']) is num ? ((json['until'] ?? src['until']) as num).toInt() : null,
      endedAt: (json['endedAt'] ?? src['endedAt']) is num ? ((json['endedAt'] ?? src['endedAt']) as num).toInt() : null,
      handoffRevision: (json['handoffRevision'] ?? src['handoffRevision']) is num
          ? ((json['handoffRevision'] ?? src['handoffRevision']) as num).toInt()
          : null,
      startRequestId: _as<String>(json['startRequestId']) ?? _as<String>(src['startRequestId']),
      primarySessionId: _as<String>(json['primaryLeaderSessionId']) ?? _as<String>(src['primarySessionId']),
      deputySessionId: _as<String>(json['deputySessionId']) ?? _as<String>(src['deputySessionId']),
      effectiveLeaderSessionId: _as<String>(json['effectiveLeaderSessionId']),
      handoff: json['handoff'] is Map
          ? TeamHandoffPackage.fromJson((json['handoff'] as Map).cast<String, dynamic>())
          : null,
      lastResult: json['lastResult'] is Map
          ? TeamLeaderLastResult.fromJson((json['lastResult'] as Map).cast<String, dynamic>())
          : null,
    );
  }

  final String termId;
  final String phase;
  final int revision;
  final int leadershipEpoch;
  final int? since;
  final int? until;

  /// 已結束任期的結束時間（UTC 毫秒；進行中為 null）。
  final int? endedAt;
  final int? handoffRevision;
  final String? startRequestId;
  final String? primarySessionId;
  final String? deputySessionId;
  final String? effectiveLeaderSessionId;
  final TeamHandoffPackage? handoff;
  final TeamLeaderLastResult? lastResult;

  bool get isEnded => endedAt != null || phase == 'returned' || phase == 'failed' || phase == 'archived';
}

/// `POST L` 與 `POST L/{termId}/return` 的 202 回應。
class TeamLeaderLeaveStartResult {
  const TeamLeaderLeaveStartResult({
    required this.termId,
    required this.phase,
    required this.revision,
    required this.leadershipEpoch,
  });

  factory TeamLeaderLeaveStartResult.fromJson(Map<String, dynamic> json) => TeamLeaderLeaveStartResult(
    termId: _as<String>(json['termId']) ?? _as<String>(json['id']) ?? '',
    phase: _as<String>(json['phase']) ?? 'handingOver',
    revision: _int(json['revision']),
    leadershipEpoch: _int(json['leadershipEpoch']),
  );

  final String termId;
  final String phase;
  final int revision;
  final int leadershipEpoch;
}

/// 409 `leader_busy` 解析結果。
class TeamLeaderBusyError {
  const TeamLeaderBusyError({required this.message, required this.blockers});

  final String message;
  final List<TeamLeaderBlocker> blockers;
}

/// 團隊成員即時視圖：對應後端 `TeamMemberView`。
class TeamMember {
  const TeamMember({
    required this.sessionId,
    required this.displayName,
    required this.role,
    required this.useWorktree,
    required this.sortOrder,
    required this.agent,
    required this.status,
    required this.liveState,
    this.pendingApprovals = 0,
    this.queueLength = 0,
    this.branch,
    this.taskId,
    this.taskCode,
    this.taskTitle,
    this.args = const [],
    this.profile,
    this.contextWindow,
    this.cliStatus,
    this.progress,
    this.latestReply,
    this.activity,
    this.quota,
    this.reportsActivity = false,
    this.rolePrompt,
    this.hasRolePrompt = false,
    this.rolePromptOmitted = false,
    this.rolePromptRev,
    this.rolePromptLine,
    this.latestReview,
    this.averageScore,
    this.reviewCount = 0,
    this.hasPendingReviewField = false,
    this.pendingReview = false,
    this.pendingReviewAt,
    this.pendingLeaderReviews = const [],
    this.vacation,
    this.attention,
    this.leadershipSeat,
    this.leadershipSeatArchived = false,
    this.hasEffectiveLeaderField = false,
    this.isEffectiveLeaderRaw,
    this.colorIndex,
  });

  factory TeamMember.fromJson(Map<String, dynamic> json) => TeamMember(
    sessionId: _as<String>(json['sessionId']) ?? '',
    displayName: _as<String>(json['displayName']) ?? '',
    role: _as<String>(json['role']) ?? 'member',
    useWorktree: json['useWorktree'] == true,
    sortOrder: _int(json['sortOrder']),
    agent: _as<String>(json['agent']) ?? 'claude',
    status: _as<String>(json['status']) ?? 'running',
    liveState: _as<String>(json['liveState']) ?? 'idle',
    pendingApprovals: _int(json['pendingApprovals']),
    queueLength: _int(json['queueLength']),
    branch: _as<String>(json['branch']),
    taskId: _as<String>(json['taskId']),
    taskCode: _as<String>(json['taskCode']),
    taskTitle: _as<String>(json['taskTitle']),
    args: json['args'] is List
        ? [
            for (final item in json['args'] as List)
              if (item is String) item,
          ]
        : const [],
    profile: _as<String>(json['profile']),
    contextWindow: json['contextWindow'] is num ? (json['contextWindow'] as num).toInt() : null,
    cliStatus: json['cliStatus'] is Map ? CliStatus.fromJson((json['cliStatus'] as Map).cast<String, dynamic>()) : null,
    progress: json['progress'] is Map
        ? TeamMemberProgress.fromJson((json['progress'] as Map).cast<String, dynamic>())
        : null,
    latestReply: json['latestReply'] is Map
        ? TeamMemberProgress.fromJson((json['latestReply'] as Map).cast<String, dynamic>())
        : null,
    activity: json['activity'] is Map
        ? TeamMemberActivity.fromJson((json['activity'] as Map).cast<String, dynamic>())
        : null,
    quota: json['quota'] is Map ? TeamMemberQuota.fromJson((json['quota'] as Map).cast<String, dynamic>()) : null,
    reportsActivity: json.containsKey('activity'),
    rolePrompt: _as<String>(json['rolePrompt']),
    hasRolePrompt: json.containsKey('rolePrompt') || json['rolePromptOmitted'] == true,
    rolePromptOmitted: json['rolePromptOmitted'] == true,
    rolePromptRev: _as<String>(json['rolePromptRev']),
    rolePromptLine: _as<String>(json['rolePromptPreview']) ?? rolePromptPreview(_as<String>(json['rolePrompt'])),
    latestReview: json['latestReview'] is Map
        ? TeamMemberLatestReview.fromJson((json['latestReview'] as Map).cast<String, dynamic>())
        : null,
    averageScore: json['averageScore'] is num ? (json['averageScore'] as num).toDouble() : null,
    reviewCount: _int(json['reviewCount']),
    hasPendingReviewField: json.containsKey('pendingReview'),
    pendingReview: json['pendingReview'] == true,
    pendingReviewAt: json['pendingReviewAt'] is num ? (json['pendingReviewAt'] as num).toInt() : null,
    pendingLeaderReviews: [
      for (final item in json['pendingLeaderReviews'] as List? ?? const [])
        if (item is Map) TeamPendingLeaderReview.fromJson(item.cast<String, dynamic>()),
    ],
    vacation: json['vacation'] is Map
        ? TeamMemberVacation.fromJson((json['vacation'] as Map).cast<String, dynamic>())
        : null,
    attention: json['attention'] is Map
        ? TeamAttention.fromJson((json['attention'] as Map).cast<String, dynamic>())
        : null,
    leadershipSeat: _as<String>(json['leadershipSeat']),
    leadershipSeatArchived: json['leadershipSeatArchived'] == true,
    hasEffectiveLeaderField: json.containsKey('isEffectiveLeader'),
    isEffectiveLeaderRaw: json.containsKey('isEffectiveLeader') ? json['isEffectiveLeader'] == true : null,
    colorIndex: json['colorIndex'] is num ? (json['colorIndex'] as num).toInt() : null,
  );

  final String sessionId;
  final String displayName;
  final String role;
  final bool useWorktree;
  final int sortOrder;
  final String agent;
  final String status;

  /// 後端彙總的即時狀態：`standby`、`running`、`waiting_approval`、`blocked`、`done`、`idle`、`sleeping`、`ended`。
  final String liveState;
  final int pendingApprovals;
  final int queueLength;
  final String? branch;
  final String? taskId;
  final String? taskCode;
  final String? taskTitle;

  /// 啟動該成員時帶上的 CLI 參數（舊摘要沒有時為空清單）。
  final List<String> args;
  final int? contextWindow;

  /// 指定的設定檔（配置 ID；舊摘要沒有時為 null）。
  final String? profile;

  /// 後端彙總的 CLI 狀態（格式同對話紀錄 `status`；舊摘要或尚未有紀錄時為 null）。
  final CliStatus? cliStatus;

  /// 這一輪最新一則助理回覆與時間（新一輪開始時清掉；舊摘要沒有時為 null）。
  final TeamMemberProgress? progress;

  /// 最近一則助理回覆的開頭與時間，停下來之後仍保留；左側欄成員列的第二行用（舊後端沒有時為 null）。
  final TeamMemberProgress? latestReply;

  /// 這一輪最近一次執行的命令或工具（新一輪開始或空閒時是 null）。
  final TeamMemberActivity? activity;

  /// 額度用完（沒用完、舊的後端是 null）。
  final TeamMemberQuota? quota;

  /// 摘要帶著 `activity` 這一欄（值可以是 null）：後端會把成員的回覆寫成 `reply` 事件，團隊頁照「一則訊息
  /// 一組」排；舊的後端沒有這一欄，照原本的時間線排。
  final bool reportsActivity;

  /// 成員的角色說明（沒有設定時是 null）：第一次收到團隊的消息或任務時附上，修改後隨下一則送達。
  final String? rolePrompt;

  /// 摘要帶著 `rolePrompt` 這一欄（值可以是 null），或標明省略：後端能維護角色說明；舊的後端沒有，頁面不放編輯入口。
  final bool hasRolePrompt;

  /// 精簡摘要沒有帶角色說明全文：[rolePrompt] 是 null 不代表沒有設定，編輯前要先讀 `GET /teams/{id}/members/{sid}`。
  final bool rolePromptOmitted;

  /// 省略全文時的內容指紋（沒有設定時是 null）：跟讀到全文時的不同，就是別處改過。
  final String? rolePromptRev;

  /// 角色說明的第一行（成員列的預覽；沒有設定時是 null）。
  final String? rolePromptLine;

  /// 最近一次統籌評價（舊後端或尚未評價為 null）。
  final TeamMemberLatestReview? latestReview;

  /// 歷次評價平均分（尚未評價為 null）。
  final double? averageScore;

  /// 歷次評價次數（舊後端為 0）。
  final int reviewCount;

  /// 後端摘要是否帶有權威 `pendingReview` 欄位（新版後端直接反映 `team_review_requests` 表，舊後端為 false）。
  final bool hasPendingReviewField;

  /// 後端回報該成員目前是否在等待統籌評價。
  final bool pendingReview;

  /// 後端記錄的本次待評價請求建立時間（毫秒；未在等待或舊後端為 null）。
  final int? pendingReviewAt;

  /// 該一般成員目前尚未提交的「评价统筹」待決請求清單（統籌席位或舊後端為空）。
  final List<TeamPendingLeaderReview> pendingLeaderReviews;

  /// 成員休假狀態（不在休假中或舊後端為 null；統籌不休假）。
  final TeamMemberVacation? vacation;

  /// 成員目前負責任務最高優先的看守異常（無異常或舊後端為 null）。
  final TeamAttention? attention;

  /// 統籌席位標記：`primary`（原統籌）、`deputy`（臨時統籌）或 null（普通成員／舊後端）。
  final String? leadershipSeat;

  /// 是否為已卸任封存的歷史代理席位（不計入一般成員或當值候選，顯示「已封存」）。
  final bool leadershipSeatArchived;

  /// 後端是否明確回傳 `isEffectiveLeader` 欄位。
  final bool hasEffectiveLeaderField;

  /// 後端回傳的 `isEffectiveLeader` 原始布林值（舊後端未帶此欄時為 null）。
  final bool? isEffectiveLeaderRaw;

  /// 固定顏色的編號（0–7；統籌席位與舊後端為 null）。取顏色用 [TeamSummary.colorIndexOf]，它會替舊後端照清單先後補號。
  final int? colorIndex;

  /// 是否為原統籌席位（保留組織身分，休假代理期間仍為 true）。
  bool get isPrimaryLeader =>
      !leadershipSeatArchived && (leadershipSeat == 'primary' || (leadershipSeat == null && role == 'leader'));

  /// 是否為臨時統籌代理席位（`leadershipSeat == 'deputy'` 或 `role == 'acting_leader'`）。
  bool get isDeputyLeader => !leadershipSeatArchived && (leadershipSeat == 'deputy' || role == 'acting_leader');

  /// 是否屬於統籌席位（原統籌或臨時統籌；不進入一般成員休假、評價、轉派與自動休眠）。
  bool get isLeadershipSeat => isPrimaryLeader || isDeputyLeader;

  /// 是否屬於任何統籌席位（含原統籌、當值臨時統籌與已卸任封存的代理席位；用於獨立歸檔的統籌工作評價與反思訪談）。
  bool get isAnyLeadershipSeat =>
      isLeadershipSeat ||
      leadershipSeatArchived ||
      role == 'acting_leader' ||
      leadershipSeat == 'deputy' ||
      leadershipSeat == 'primary';

  /// 是否為目前實際當值的統籌：新後端照 `isEffectiveLeader`（交接凍結期間兩席皆為 false），舊後端回落至 `role == 'leader'`。
  bool get isEffectiveLeader => isEffectiveLeaderRaw ?? (role == 'leader');

  /// 是否為目前當值統籌（向下相容既有呼叫點；若要排除兩席普通成員操作請使用 [isLeadershipSeat]）。
  bool get isLeader => hasEffectiveLeaderField ? isEffectiveLeader : isPrimaryLeader;

  /// 普通成員是否處於休假中（統籌與已封存歷史代理席位不計為普通成員休假）。
  bool get isOnVacation => !isLeadershipSeat && !leadershipSeatArchived && vacation != null;
  bool get isStandby => liveState == 'standby' || sessionId.startsWith('pending:');
  // 原統籌、臨時統籌與已封存歷史代理席位皆不參與普通成員自動休眠計數。
  bool get isSleeping => !isLeadershipSeat && !leadershipSeatArchived && liveState == 'sleeping';
  bool get isRunning => liveState == 'running';
  bool get isWaitingApproval => liveState == 'waiting_approval';

  /// 成員正在執行或等待審批：這兩種狀態下在名稱旁即時顯示最新進度。
  bool get isWorking => isRunning || isWaitingApproval;
  bool get isBlocked => liveState == 'blocked';
  bool get isDone => liveState == 'done';
  bool get needsWake => isStandby || isSleeping || liveState == 'ended';
  bool get isEnded => liveState == 'ended';
  bool get isQuotaExhausted => liveState == 'quota_exhausted';
  bool get needsAttention => isWaitingApproval || isBlocked || attention != null;

  // 推送來的摘要每次都是新的物件：照內容比，沒變的不必整頁重建（見 state/teams.dart 的 `_spaceChanged`）。
  @override
  bool operator ==(Object other) =>
      other is TeamMember &&
      other.sessionId == sessionId &&
      other.displayName == displayName &&
      other.role == role &&
      other.useWorktree == useWorktree &&
      other.sortOrder == sortOrder &&
      other.agent == agent &&
      other.status == status &&
      other.liveState == liveState &&
      other.pendingApprovals == pendingApprovals &&
      other.queueLength == queueLength &&
      other.branch == branch &&
      other.taskId == taskId &&
      other.taskCode == taskCode &&
      other.taskTitle == taskTitle &&
      other.profile == profile &&
      _sameStrings(other.args, args) &&
      _sameCliStatus(other.cliStatus, cliStatus) &&
      other.progress == progress &&
      other.latestReply == latestReply &&
      other.activity == activity &&
      other.quota == quota &&
      other.reportsActivity == reportsActivity &&
      other.rolePrompt == rolePrompt &&
      other.hasRolePrompt == hasRolePrompt &&
      other.rolePromptOmitted == rolePromptOmitted &&
      other.rolePromptRev == rolePromptRev &&
      other.rolePromptLine == rolePromptLine &&
      other.latestReview == latestReview &&
      other.averageScore == averageScore &&
      other.reviewCount == reviewCount &&
      other.hasPendingReviewField == hasPendingReviewField &&
      other.pendingReview == pendingReview &&
      other.pendingReviewAt == pendingReviewAt &&
      _samePendingLeaderReviews(other.pendingLeaderReviews, pendingLeaderReviews) &&
      other.vacation == vacation &&
      other.attention == attention &&
      other.leadershipSeat == leadershipSeat &&
      other.leadershipSeatArchived == leadershipSeatArchived &&
      other.hasEffectiveLeaderField == hasEffectiveLeaderField &&
      other.isEffectiveLeaderRaw == isEffectiveLeaderRaw &&
      other.colorIndex == colorIndex;

  @override
  int get hashCode => Object.hash(
    sessionId,
    displayName,
    role,
    useWorktree,
    sortOrder,
    agent,
    status,
    liveState,
    pendingApprovals,
    queueLength,
    branch,
    taskId,
    taskCode,
    taskTitle,
    profile,
    Object.hashAll(args),
    _cliStatusHash(cliStatus),
    progress,
    latestReply,
    Object.hash(
      activity,
      quota,
      reportsActivity,
      rolePrompt,
      hasRolePrompt,
      Object.hash(rolePromptOmitted, rolePromptRev, rolePromptLine),
      latestReview,
      averageScore,
      reviewCount,
      hasPendingReviewField,
      pendingReview,
      pendingReviewAt,
      Object.hashAll(pendingLeaderReviews),
      vacation,
      attention,
      leadershipSeat,
      leadershipSeatArchived,
      hasEffectiveLeaderField,
      isEffectiveLeaderRaw,
      colorIndex,
    ),
  );
}

bool _sameStrings(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _samePendingLeaderReviews(List<TeamPendingLeaderReview> a, List<TeamPendingLeaderReview> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _sameReviewableLeaders(List<TeamReviewableLeader> a, List<TeamReviewableLeader> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _samePlanLimits(List<PlanLimit>? a, List<PlanLimit>? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].kind != b[i].kind ||
        a[i].usedPercent != b[i].usedPercent ||
        a[i].resetsAt != b[i].resetsAt ||
        a[i].windowMinutes != b[i].windowMinutes) {
      return false;
    }
  }
  return true;
}

bool _sameCliStatus(CliStatus? a, CliStatus? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.model == b.model &&
      a.modelName == b.modelName &&
      a.effort == b.effort &&
      a.permissionMode == b.permissionMode &&
      a.speed == b.speed &&
      a.contextTokens == b.contextTokens &&
      a.contextWindow == b.contextWindow &&
      _samePlanLimits(a.limits, b.limits);
}

int _cliStatusHash(CliStatus? s) => s == null
    ? 0
    : Object.hash(
        s.model,
        s.modelName,
        s.effort,
        s.permissionMode,
        s.speed,
        s.contextTokens,
        s.contextWindow,
        s.limits == null
            ? 0
            : Object.hashAll([
                for (final l in s.limits!) Object.hash(l.kind, l.usedPercent, l.resetsAt, l.windowMinutes),
              ]),
      );

class TeamStats {
  const TeamStats({
    this.totalTasks = 0,
    this.doneTasks = 0,
    this.runningMembers = 0,
    this.waitingApprovals = 0,
    this.blockedTasks = 0,
    this.attentionTasks = 0,
    this.unmergedBranches = 0,
    this.verifyRunning = 0,
    this.verifyQueued = 0,
    this.pendingItems,
    this.attentionCount,
  });

  factory TeamStats.fromJson(Map<String, dynamic> json) => TeamStats(
    totalTasks: _int(json['totalTasks']),
    doneTasks: _int(json['doneTasks']),
    runningMembers: _int(json['runningMembers']),
    waitingApprovals: _int(json['waitingApprovals']),
    blockedTasks: _int(json['blockedTasks']),
    attentionTasks: _int(json['attentionTasks']),
    unmergedBranches: _int(json['unmergedBranches']),
    verifyRunning: _int(json['verifyRunning']),
    verifyQueued: _int(json['verifyQueued']),
    pendingItems: json['pendingItems'] is num ? (json['pendingItems'] as num).toInt() : null,
    attentionCount: json['attentionCount'] is num ? (json['attentionCount'] as num).toInt() : null,
  );

  final int totalTasks;
  final int doneTasks;
  final int runningMembers;
  final int waitingApprovals;
  final int blockedTasks;

  /// 有未解除看守異常的任務數（按 taskId 去重；已暫停者同時計入 [blockedTasks]，不可直接將兩欄相加，契約第六節）。
  final int attentionTasks;

  /// 還有東西沒進 base 的成員分支（有還沒合併的提交或沒提交的改動，後端在背景定時算）。
  final int unmergedBranches;

  /// 這個團隊正在執行、排隊中的驗證（後端第 19 節的驗證佇列；舊的後端沒有，是 0）。
  final int verifyRunning;
  final int verifyQueued;

  /// 後端照 [teamPendingCount] 同一條規則算好的「待处理」：需要使用者或統籌採取行動的事，同一件只算一次。舊的後端沒有，是 null。
  final int? pendingItems;

  /// 全團隊去重後的待處理總數：`pendingItems` 加上開放需求中 `pendingItems` 未計入的流程關卡與共同等待。舊的後端沒有，是 null。
  final int? attentionCount;

  int get alertCount => waitingApprovals + blockedTasks;
  bool get allDone => totalTasks > 0 && doneTasks == totalTasks;

  @override
  bool operator ==(Object other) =>
      other is TeamStats &&
      other.totalTasks == totalTasks &&
      other.doneTasks == doneTasks &&
      other.runningMembers == runningMembers &&
      other.waitingApprovals == waitingApprovals &&
      other.blockedTasks == blockedTasks &&
      other.attentionTasks == attentionTasks &&
      other.unmergedBranches == unmergedBranches &&
      other.verifyRunning == verifyRunning &&
      other.verifyQueued == verifyQueued &&
      other.pendingItems == pendingItems &&
      other.attentionCount == attentionCount;

  @override
  int get hashCode => Object.hash(
    totalTasks,
    doneTasks,
    runningMembers,
    waitingApprovals,
    blockedTasks,
    attentionTasks,
    unmergedBranches,
    verifyRunning,
    verifyQueued,
    pendingItems,
    attentionCount,
  );
}

/// 團隊摘要攜帶的需求簡表（對應後端 `TeamSummary.requirements`）。
class TeamSummaryRequirement {
  const TeamSummaryRequirement({required this.id, required this.title, required this.status});

  factory TeamSummaryRequirement.fromJson(Map<String, dynamic> json) => TeamSummaryRequirement(
    id: _as<String>(json['id']) ?? '',
    title: _as<String>(json['title']) ?? '',
    status: _as<String>(json['status']) ?? 'open',
  );

  final String id;
  final String title;
  final String status;

  bool get open => status == 'open';

  @override
  bool operator ==(Object other) =>
      other is TeamSummaryRequirement && other.id == id && other.title == title && other.status == status;

  @override
  int get hashCode => Object.hash(id, title, status);
}

class TeamSummary {
  const TeamSummary({
    required this.id,
    required this.name,
    required this.projectId,
    required this.autoWorktree,
    required this.status,
    required this.createdAt,
    required this.updatedAt,
    required this.members,
    required this.stats,
    this.idleSleepMinutes = 10,
    this.notifyLeader = true,
    this.watchdogProfile = 'standard',
    this.watchdog,
    this.lastSeq = 0,
    this.revision = 0,
    this.verifyRequestRevision = 0,
    this.server,
    this.leadershipEpoch = 0,
    this.primaryLeaderSessionId,
    this.actingLeader,
    this.effectiveLeaderSessionId,
    this.hasLeadershipFields = false,
    this.leaderVacation,
    this.leaderHandoffDraft,
    this.lastLeaderTermId,
    this.reviewableLeaders = const [],
    this.requirements = const [],
    this.hasRequirementsField = false,
    this.batches = const [],
    this.flowPendingCount,
    this.attentionCount,
  });

  factory TeamSummary.fromJson(Map<String, dynamic> json, {String? server}) => TeamSummary(
    id: _as<String>(json['id']) ?? '',
    name: _as<String>(json['name']) ?? '',
    projectId: _as<String>(json['projectId']) ?? '',
    autoWorktree: json['autoWorktree'] != false,
    idleSleepMinutes: json['idleSleepMinutes'] is num ? (json['idleSleepMinutes'] as num).toInt() : 10,
    notifyLeader: json['notifyLeader'] != false,
    watchdogProfile: json['watchdogProfile'] == 'relaxed' ? 'relaxed' : 'standard',
    watchdog: json['watchdog'] is Map
        ? TeamWatchdogSummary.fromJson((json['watchdog'] as Map).cast<String, dynamic>())
        : null,
    status: _as<String>(json['status']) ?? 'active',
    createdAt: _int(json['createdAt']),
    updatedAt: _int(json['updatedAt']),
    members: [
      for (final item in json['members'] as List? ?? const [])
        if (item is Map) TeamMember.fromJson(item.cast<String, dynamic>()),
    ],
    stats: json['stats'] is Map
        ? TeamStats.fromJson((json['stats'] as Map).cast<String, dynamic>())
        : const TeamStats(),
    lastSeq: _int(json['lastSeq']),
    revision: _int(json['revision']),
    verifyRequestRevision: _int(json['verifyRequestRevision']),
    server: server ?? _as<String>(json['server']),
    leadershipEpoch: _int(json['leadershipEpoch']),
    primaryLeaderSessionId: _as<String>(json['primaryLeaderSessionId']),
    actingLeader: json['actingLeader'] is Map
        ? TeamActingLeader.fromJson((json['actingLeader'] as Map).cast<String, dynamic>())
        : null,
    effectiveLeaderSessionId: _as<String>(json['effectiveLeaderSessionId']),
    hasLeadershipFields:
        json.containsKey('effectiveLeaderSessionId') ||
        json.containsKey('leadershipEpoch') ||
        json.containsKey('leaderVacation'),
    leaderVacation: json['leaderVacation'] is Map
        ? TeamLeaderVacation.fromJson((json['leaderVacation'] as Map).cast<String, dynamic>())
        : null,
    leaderHandoffDraft: json['leaderHandoffDraft'] is Map
        ? TeamLeaderHandoffDraft.fromJson((json['leaderHandoffDraft'] as Map).cast<String, dynamic>())
        : null,
    lastLeaderTermId: () {
      final raw = _as<String>(json['lastLeaderTermId'])?.trim();
      return (raw == null || raw.isEmpty) ? null : raw;
    }(),
    reviewableLeaders: [
      for (final item in json['reviewableLeaders'] as List? ?? const [])
        if (item is Map) TeamReviewableLeader.fromJson(item.cast<String, dynamic>()),
    ],
    requirements: [
      for (final item in json['requirements'] as List? ?? const [])
        if (item is Map) TeamSummaryRequirement.fromJson(item.cast<String, dynamic>()),
    ],
    hasRequirementsField: json.containsKey('requirements'),
    batches: [
      for (final item in json['batches'] as List? ?? const [])
        if (item is Map) TeamBatch.fromJson(item.cast<String, dynamic>()),
    ],
    flowPendingCount: json['flowPendingCount'] is num
        ? (json['flowPendingCount'] as num).toInt()
        : (json['stats'] is Map && (json['stats'] as Map)['flowPendingCount'] is num)
        ? ((json['stats'] as Map)['flowPendingCount'] as num).toInt()
        : null,
    attentionCount: json['attentionCount'] is num
        ? (json['attentionCount'] as num).toInt()
        : (json['stats'] is Map && (json['stats'] as Map)['attentionCount'] is num)
        ? ((json['stats'] as Map)['attentionCount'] as num).toInt()
        : null,
  );

  final String id;
  final String name;
  final String projectId;
  final bool autoWorktree;
  final int idleSleepMinutes;

  /// 成員做完一輪、任務暫停時自動通知統籌（團隊設定的「成员完成后通知统筹」；舊的後端沒有此欄位，當成打開）。
  final bool notifyLeader;

  /// 異常提醒期限檔位：`standard`（60 秒未開始、15 分鐘無進展）或 `relaxed`（120 秒、30 分鐘）。
  final String watchdogProfile;

  /// 團隊級看守與統籌通知投遞摘要（舊後端為 null）。
  final TeamWatchdogSummary? watchdog;
  final String status;
  final int createdAt;
  final int updatedAt;
  final List<TeamMember> members;
  final TeamStats stats;
  final int lastSeq;

  /// 後端建這份摘要時的修訂號（越新越大，舊的後端沒有、是 0）：照它認出兩份摘要哪一份比較新，見 [teamSummaryNewer]。
  final int revision;

  /// 本團隊沿用驗證而未新增時間線事件的更新序號（舊後端為 0）。
  final int verifyRequestRevision;

  /// 所屬伺服器識別碼（本機為 null，中轉或直連其他伺服器為該台 ID）。
  final String? server;

  /// 每隊單調遞增的職權版本（舊後端為 0）。
  final int leadershipEpoch;

  /// 原統籌會話 ID（舊後端為 null，退回從 `members` 找 `role == 'leader'`）。
  final String? primaryLeaderSessionId;

  /// 目前已任職的臨時統籌摘要（無代理或未確認前為 null；歸還提交前仍指向已任職的代理）。
  final TeamActingLeader? actingLeader;

  /// 目前可寫的當值統籌會話 ID（交接凍結中明確為 null；舊後端沒帶此欄時見 [hasLeadershipFields]）。
  final String? effectiveLeaderSessionId;

  /// 後端摘要是否已帶統籌任期欄位（用於區分「交接凍結無當值」與「舊後端未提供欄位」）。
  final bool hasLeadershipFields;

  /// 進行中或已生效的統籌休假任期（無休假或已結束為 null）。
  final TeamLeaderVacation? leaderVacation;

  /// 統籌交接說明草稿狀態（獨立於任期，首次休假前亦可撰寫）。
  final TeamLeaderHandoffDraft? leaderHandoffDraft;

  /// 最近一次統籌休假任期 ID（休假結束後用於查看最近交接詳情；舊後端為 null）。
  final String? lastLeaderTermId;

  /// 可由普通成員單獨評價的統籌席位清單（原統籌、當值或已卸任的臨時統籌；舊後端為空）。
  final List<TeamReviewableLeader> reviewableLeaders;

  /// 統籌登記的需求摘要（團隊清單只帶開放需求；團隊詳情帶全部需求）。
  final List<TeamSummaryRequirement> requirements;
  final bool hasRequirementsField;

  /// 統籌登記的批次：推送的摘要只帶未結束的（running、integrating）；讀團隊詳情時後端換成全部（含已合入、已取消），
  /// 所以用到的地方一律照 [openBatches] 只看未結束的。舊的後端沒有這個欄位，是空的。
  final List<TeamBatch> batches;

  /// 開放需求內需使用者處理的去重待決數（供「需求」頁籤角標使用）。
  final int? flowPendingCount;

  /// 全團隊去重後的待處理總數（含需求內關卡與需求外審批／統籌等待／看守阻擋）。
  final int? attentionCount;

  List<TeamSummaryRequirement> get openRequirements => [
    for (final req in requirements)
      if (req.open) req,
  ];

  List<TeamBatch> get openBatches => [
    for (final batch in batches)
      if (batch.open) batch,
  ];

  bool get archived => status == 'archived';

  /// 原統籌成員（不因休假代理而轉移）。
  TeamMember? get primaryLeader {
    if (primaryLeaderSessionId != null && primaryLeaderSessionId!.isNotEmpty) {
      final matched = memberBySession(primaryLeaderSessionId!);
      if (matched != null) return matched;
    }
    return members.where((m) => m.isPrimaryLeader).firstOrNull;
  }

  /// 臨時統籌成員（代理當值、候任確認中或歸還中）。
  TeamMember? get actingLeaderMember {
    final sid = actingLeader?.sessionId ?? leaderVacation?.deputySessionId;
    if (sid != null && sid.isNotEmpty) {
      final matched = memberBySession(sid);
      if (matched != null) return matched;
    }
    return members.where((m) => m.isDeputyLeader).firstOrNull;
  }

  /// 目前實際當值的統籌成員：
  /// - 優先依 `effectiveLeaderSessionId`；
  /// - 若新後端明確宣告交接凍結中（`effectiveLeaderSessionId == null` 且處於 `handingOver`/`returning`），回傳 null；
  /// - 否則依 `members[].isEffectiveLeader`，舊後端退回原統籌。
  TeamMember? get effectiveLeader {
    if (effectiveLeaderSessionId != null && effectiveLeaderSessionId!.isNotEmpty) {
      return memberBySession(effectiveLeaderSessionId!);
    }
    if (hasLeadershipFields && (leaderVacation?.isTransitioning == true || effectiveLeaderSessionId == null)) {
      final flagged = members.where((m) => m.hasEffectiveLeaderField && m.isEffectiveLeader).firstOrNull;
      if (flagged != null) return flagged;
      if (leaderVacation?.isTransitioning == true) return null;
      if (members.any((m) => m.hasEffectiveLeaderField)) return null;
    }
    return members.where((m) => m.isEffectiveLeader).firstOrNull ?? primaryLeader;
  }

  /// 團隊頁應連結的統籌會話：優先當值統籌；代理生效（`active`）或歸還中（`returning`）優先連代理，開始交接中維持原席。
  TeamMember? get connectedLeaderMember {
    if (effectiveLeader case final active?) return active;
    if (leaderVacation?.isActive == true || leaderVacation?.isReturning == true) {
      return actingLeaderMember ?? primaryLeader;
    }
    if (leaderVacation?.isHandingOver == true) return primaryLeader ?? actingLeaderMember;
    return primaryLeader ?? actingLeaderMember;
  }

  /// 是否屬於本團隊的統籌席位（原席、代理席或目前當值會話）。
  bool isLeadershipSession(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) return false;
    if (sessionId == effectiveLeaderSessionId ||
        sessionId == primaryLeaderSessionId ||
        sessionId == actingLeader?.sessionId ||
        sessionId == leaderVacation?.deputySessionId) {
      return true;
    }
    return memberBySession(sessionId)?.isLeadershipSeat == true;
  }

  /// 排除已封存歷史代理席位後的名冊成員（供成員卡、側欄、現場、@ 選單與計數使用；
  /// 歷史事件查名稱請改用 [memberBySession] 或 [members]）。
  List<TeamMember> get activeMembers => [
    for (final member in members)
      if (!member.leadershipSeatArchived) member,
  ];

  /// 成員固定顏色的編號；統籌席位（含已卸任的代理）是 null，固定用品牌色。舊後端沒有編號時照名冊先後補號。
  int? colorIndexOf(String sessionId) => memberColorIndicesOf(
    members,
    idOf: (member) => member.sessionId,
    isLeaderOf: (member) => member.isAnyLeadershipSeat,
    colorIndexOf: (member) => member.colorIndex,
  )[sessionId];

  /// 排除原統籌、臨時統籌與已封存歷史代理席位後的普通成員清單。
  List<TeamMember> get regularMembers => [
    for (final member in members)
      if (!member.isLeadershipSeat && !member.leadershipSeatArchived) member,
  ];

  /// 已卸任封存的歷史臨時統籌席位清單（供檢視其獨立歸檔的工作評價與反思訪談）。
  List<TeamMember> get archivedDeputyMembers => [
    for (final member in members)
      if (member.leadershipSeatArchived) member,
  ];

  /// 普通成員是否全數處於休假中（允許全員休假並顯示「当前没有可接任务的成员」）。
  bool get allRegularMembersOnVacation {
    final regular = regularMembers;
    return regular.isNotEmpty && regular.every((m) => m.isOnVacation);
  }

  /// 尚未載入任務與事件詳情時的待處理數（綜合 `stats` 與 `members[].attention` 去重，並計入統籌無法接收通知；
  /// 同一成員名下有多筆不同狀態任務而摘要只帶最高優先一筆時，仍為去重下限，載入詳情後以 [teamPendingCount] 為準）。
  int get summaryAlertCount {
    final approvals = stats.waitingApprovals;
    final blocked = stats.blockedTasks;
    final attTasks = stats.attentionTasks;
    final overlapApprovals = members.where((m) => m.attention?.isWaiting ?? false).length;
    // 達到輪次上限的任務一定已暫停。會話結束而暫停的，摘要沒有寫是哪一項任務受阻，無法去重。
    final overlapBlocked = members.where((m) => m.attention?.kind == 'roundLimit').length;
    final taskAlerts = math.max<int>(
      approvals + blocked,
      attTasks + math.max<int>(0, approvals - overlapApprovals) + math.max<int>(0, blocked - overlapBlocked),
    );
    return taskAlerts + ((watchdog?.isLeaderUnavailable ?? false) ? 1 : 0);
  }

  /// 只有摘要時的「待处理」數：支援需求流程圖時優先取全團隊去重總數 `attentionCount`；連上尚無該欄位的舊內核時取
  /// `flowPendingCount` 與原有算法的較大值，確保需求外的審批與統籌等待不會因 `flowPendingCount` 為 0 而漏算。
  int alertCountFor({required bool watchdogEnabled, bool preferFlowPending = false}) {
    final legacy = stats.pendingItems ?? (watchdogEnabled ? summaryAlertCount : stats.alertCount);
    if (preferFlowPending) {
      final resolvedAttention = attentionCount ?? stats.attentionCount;
      if (resolvedAttention != null) return resolvedAttention;
      if (flowPendingCount != null) return math.max(flowPendingCount!, legacy);
    }
    return legacy;
  }

  TeamMember? memberBySession(String sessionId) {
    for (final member in members) {
      if (member.sessionId == sessionId) return member;
    }
    return null;
  }

  TeamSummary withServer(String? next) => server == next
      ? this
      : TeamSummary(
          id: id,
          name: name,
          projectId: projectId,
          autoWorktree: autoWorktree,
          idleSleepMinutes: idleSleepMinutes,
          notifyLeader: notifyLeader,
          watchdogProfile: watchdogProfile,
          watchdog: watchdog,
          status: status,
          createdAt: createdAt,
          updatedAt: updatedAt,
          members: members,
          stats: stats,
          lastSeq: lastSeq,
          revision: revision,
          verifyRequestRevision: verifyRequestRevision,
          server: next,
          leadershipEpoch: leadershipEpoch,
          primaryLeaderSessionId: primaryLeaderSessionId,
          actingLeader: actingLeader,
          effectiveLeaderSessionId: effectiveLeaderSessionId,
          hasLeadershipFields: hasLeadershipFields,
          leaderVacation: leaderVacation,
          leaderHandoffDraft: leaderHandoffDraft,
          lastLeaderTermId: lastLeaderTermId,
          reviewableLeaders: reviewableLeaders,
          requirements: requirements,
          hasRequirementsField: hasRequirementsField,
          batches: batches,
          flowPendingCount: flowPendingCount,
          attentionCount: attentionCount,
        );

  @override
  bool operator ==(Object other) =>
      other is TeamSummary &&
      other.id == id &&
      other.name == name &&
      other.projectId == projectId &&
      other.autoWorktree == autoWorktree &&
      other.idleSleepMinutes == idleSleepMinutes &&
      other.notifyLeader == notifyLeader &&
      other.watchdogProfile == watchdogProfile &&
      other.watchdog == watchdog &&
      other.status == status &&
      other.createdAt == createdAt &&
      other.updatedAt == updatedAt &&
      other.stats == stats &&
      other.lastSeq == lastSeq &&
      other.revision == revision &&
      other.verifyRequestRevision == verifyRequestRevision &&
      other.server == server &&
      other.leadershipEpoch == leadershipEpoch &&
      other.primaryLeaderSessionId == primaryLeaderSessionId &&
      other.actingLeader == actingLeader &&
      other.effectiveLeaderSessionId == effectiveLeaderSessionId &&
      other.hasLeadershipFields == hasLeadershipFields &&
      other.leaderVacation == leaderVacation &&
      other.leaderHandoffDraft == leaderHandoffDraft &&
      other.lastLeaderTermId == lastLeaderTermId &&
      _sameReviewableLeaders(other.reviewableLeaders, reviewableLeaders) &&
      _sameRequirements(other.requirements, requirements) &&
      other.hasRequirementsField == hasRequirementsField &&
      _sameBatches(other.batches, batches) &&
      _sameMembers(other.members, members) &&
      other.flowPendingCount == flowPendingCount &&
      other.attentionCount == attentionCount;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    updatedAt,
    lastSeq,
    revision,
    verifyRequestRevision,
    server,
    watchdogProfile,
    watchdog,
    Object.hashAll(members),
    stats,
    Object.hash(
      leadershipEpoch,
      primaryLeaderSessionId,
      actingLeader,
      effectiveLeaderSessionId,
      hasLeadershipFields,
      leaderVacation,
      leaderHandoffDraft,
      lastLeaderTermId,
      Object.hashAll(reviewableLeaders),
      Object.hashAll(requirements),
      hasRequirementsField,
      flowPendingCount,
      attentionCount,
    ),
  );
}

bool _sameRequirements(List<TeamSummaryRequirement> a, List<TeamSummaryRequirement> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _sameBatches(List<TeamBatch> a, List<TeamBatch> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 統籌登記的批次（後端 `dashboard::TeamBatch`；面板另有帶任務計數的 `DashboardBatch`）。狀態只有 `running`、
/// `integrating`、`merged`、`cancelled`。
class TeamBatch {
  const TeamBatch({
    required this.id,
    required this.title,
    required this.status,
    this.requirementId,
    this.startedAt = 0,
    this.updatedAt = 0,
    this.endedAt,
    this.integratingAt,
    this.mergedCommit,
  });

  factory TeamBatch.fromJson(Map<String, dynamic> json) => TeamBatch(
    id: _as<String>(json['id']) ?? '',
    title: _as<String>(json['title']) ?? '',
    status: _as<String>(json['status']) ?? 'running',
    requirementId: _as<String>(json['requirementId']),
    startedAt: _int(json['startedAt']),
    updatedAt: _int(json['updatedAt']),
    endedAt: json['endedAt'] is num ? (json['endedAt'] as num).toInt() : null,
    integratingAt: json['integratingAt'] is num ? (json['integratingAt'] as num).toInt() : null,
    mergedCommit: _as<String>(json['mergedCommit']),
  );

  /// 合入 main 的提交（已合入的批次才有）。
  final String? mergedCommit;

  /// 編號（「B2」）。
  final String id;
  final String title;
  final String status;
  final String? requirementId;
  final int startedAt;

  /// 最後一次改動（改成整合中的那一刻也記在這裡）。
  final int updatedAt;
  final int? endedAt;

  /// 最近一次改成整合中的時刻（後端記的；改標題不動它，轉回開發中清空）。舊的後端、加欄位之前改成整合中的批次沒有。
  final int? integratingAt;

  bool get open => status == 'running' || status == 'integrating';
  bool get integrating => status == 'integrating';

  @override
  bool operator ==(Object other) =>
      other is TeamBatch &&
      other.id == id &&
      other.title == title &&
      other.status == status &&
      other.requirementId == requirementId &&
      other.startedAt == startedAt &&
      other.updatedAt == updatedAt &&
      other.endedAt == endedAt &&
      other.integratingAt == integratingAt &&
      other.mergedCommit == mergedCommit;

  @override
  int get hashCode =>
      Object.hash(id, title, status, requirementId, startedAt, updatedAt, endedAt, integratingAt, mergedCommit);
}

bool _sameMembers(List<TeamMember> a, List<TeamMember> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// `next` 比手上的 `current` 新（讀取中收到推送時，避免晚到的舊摘要蓋掉新的）。兩份都帶後端的
/// 修訂號時照它比，一樣的不算比較新（不必寫回）；舊的後端沒有修訂號，照最後一筆事件的序號與更新時間比，都一樣時內容
/// 不同就算新的（成員狀態變動時這兩個值不變）。
bool teamSummaryNewer(TeamSummary next, TeamSummary? current) {
  if (current == null) return true;
  if (next.revision > 0 && current.revision > 0) return next.revision > current.revision;
  if (next.lastSeq != current.lastSeq) return next.lastSeq > current.lastSeq;
  if (next.updatedAt != current.updatedAt) return next.updatedAt > current.updatedAt;
  return next != current;
}

/// 任務最新進度回報（`GET /teams/{id}` 的 `tasks[].latestProgress`，由成員 `team report --status running` 寫入）。
class TeamTaskProgress {
  const TeamTaskProgress({required this.text, required this.at});

  static TeamTaskProgress? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, dynamic>();
    final text = (_as<String>(map['text']) ?? '').trim();
    if (text.isEmpty) return null;
    return TeamTaskProgress(text: text, at: _int(map['at']));
  }

  /// 進度說明文字（已去頭尾空白，必為非空）。
  final String text;

  /// 回報時間（毫秒）。
  final int at;

  @override
  bool operator ==(Object other) => other is TeamTaskProgress && other.text == text && other.at == at;

  @override
  int get hashCode => Object.hash(text, at);
}

/// 任務交接檔摘要（`GET /teams/{id}` 的 `tasks[].handoff`，團隊規則設了 `heartbeat.handoffPath` 時提供）。
/// 空檔時後端回傳 `firstLine: ""`，視為沒有內容（見 [hasContent]）。
class TeamTaskHandoff {
  const TeamTaskHandoff({required this.firstLine, required this.modifiedAt});

  static TeamTaskHandoff? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, dynamic>();
    final firstLine = (_as<String>(map['firstLine']) ?? '').trim();
    final modifiedAt = _int(map['modifiedAt']);
    if (firstLine.isEmpty && modifiedAt <= 0) return null;
    return TeamTaskHandoff(firstLine: firstLine, modifiedAt: modifiedAt);
  }

  /// 交接檔第一行（已去頭尾空白；空檔時為空字串）。
  final String firstLine;

  /// 交接檔最後修改時間（毫秒）。
  final int modifiedAt;

  /// 空檔時 `firstLine` 為空字串，當成沒有內容。
  bool get hasContent => firstLine.isNotEmpty;

  @override
  bool operator ==(Object other) =>
      other is TeamTaskHandoff && other.firstLine == firstLine && other.modifiedAt == modifiedAt;

  @override
  int get hashCode => Object.hash(firstLine, modifiedAt);
}

class TeamTask {
  const TeamTask({
    required this.id,
    required this.teamId,
    required this.code,
    required this.title,
    required this.status,
    required this.createdAt,
    required this.updatedAt,
    this.assigneeSessionId,
    this.worktreeBranch,
    this.deliveredAt,
    this.finishedAt,
    this.attention,
    this.noticeRounds,
    this.requirementId,
    this.batchId,
    this.reworkOf,
    this.effectiveRequirementId,
    this.waitReason,
    this.latestProgress,
    this.handoff,
  });

  factory TeamTask.fromJson(Map<String, dynamic> json) => TeamTask(
    id: _as<String>(json['id']) ?? '',
    teamId: _as<String>(json['teamId']) ?? '',
    code: _as<String>(json['code']) ?? '',
    assigneeSessionId: _as<String>(json['assigneeSessionId']),
    title: _as<String>(json['title']) ?? '',
    status: _as<String>(json['status']) ?? 'pending',
    worktreeBranch: _as<String>(json['worktreeBranch']),
    createdAt: _int(json['createdAt']),
    updatedAt: _int(json['updatedAt']),
    deliveredAt: json['deliveredAt'] is num ? (json['deliveredAt'] as num).toInt() : null,
    finishedAt: json['finishedAt'] is num ? (json['finishedAt'] as num).toInt() : null,
    attention: json['attention'] is Map
        ? TeamAttention.fromJson((json['attention'] as Map).cast<String, dynamic>())
        : null,
    noticeRounds: json['noticeRounds'] is Map
        ? TeamTaskNoticeRounds.fromJson((json['noticeRounds'] as Map).cast<String, dynamic>())
        : null,
    requirementId: _as<String>(json['requirementId']),
    batchId: _as<String>(json['batchId']),
    reworkOf: _as<String>(json['reworkOf']),
    effectiveRequirementId: _as<String>(json['effectiveRequirementId']),
    waitReason: _as<String>(json['waitReason']),
    latestProgress: TeamTaskProgress.fromJson(json['latestProgress']),
    handoff: TeamTaskHandoff.fromJson(json['handoff']),
  );

  final String id;
  final String teamId;
  final String code;
  final String? assigneeSessionId;
  final String title;
  final String status;
  final String? worktreeBranch;
  final int createdAt;
  final int updatedAt;

  /// 任務送進成員會話的時間、轉成已完成或已取消的時間（毫秒；舊資料可能為 null）：成員卡片的「用时」照它算。
  final int? deliveredAt;
  final int? finishedAt;

  /// 任務目前最高優先的看守異常（無異常或舊後端為 null）。
  final TeamAttention? attention;

  /// 任務當期已送達統籌的驗收輪數（舊後端為 null）。
  final TeamTaskNoticeRounds? noticeRounds;

  /// 所屬的需求與批次（編號，例如「R2」「B7」）；沒有歸類或舊的執行內核是 null。
  final String? requirementId;
  final String? batchId;

  /// 這是哪一項的返工（來源任務的編號，例如「T12」）；不是返工時是 null。
  final String? reworkOf;

  /// 實際屬於哪個需求：自己標的、所屬批次的，或沿返工來源找到的。後端算好帶上（精簡詳情才有）；返工來源多半已結束、不在手上。
  final String? effectiveRequirementId;

  /// 留在佇列的原因：後端寫的整段原因（以「等待资源：」或「启动失败：」開頭）；沒有時是 null。
  final String? waitReason;

  /// 成員以 `team report --status running` 回報的最新進度；沒有時為 null。
  final TeamTaskProgress? latestProgress;

  /// 團隊規則設有 `heartbeat.handoffPath` 時的交接檔摘要；無交接檔或未啟用時為 null。
  final TeamTaskHandoff? handoff;

  /// 已完成或已取消。
  bool get ended => status == 'done' || status == 'cancelled';

  /// 照後端的精簡對照 [ref] 更新：對照只有編號、名稱、狀態、負責人與時間，其餘沿用手上的（所屬批次、返工來源、驗收輪數）。
  /// 對照的任務都已結束，看守異常、等待原因與交接檔不再適用。
  TeamTask updatedBy(TeamTask ref) => TeamTask(
    id: ref.id,
    teamId: teamId,
    code: ref.code,
    title: ref.title,
    status: ref.status,
    createdAt: ref.createdAt,
    updatedAt: ref.updatedAt,
    assigneeSessionId: ref.assigneeSessionId,
    deliveredAt: ref.deliveredAt,
    finishedAt: ref.finishedAt,
    worktreeBranch: worktreeBranch,
    noticeRounds: noticeRounds,
    requirementId: requirementId,
    batchId: batchId,
    reworkOf: reworkOf,
    effectiveRequirementId: effectiveRequirementId,
    latestProgress: latestProgress,
  );

  /// 跟對照 [ref] 相同，不必換新的一份。
  bool matches(TeamTask ref) =>
      ref.code == code &&
      ref.title == title &&
      ref.status == status &&
      ref.assigneeSessionId == assigneeSessionId &&
      ref.updatedAt == updatedAt &&
      ref.deliveredAt == deliveredAt &&
      ref.finishedAt == finishedAt;
}

class TeamEvent {
  const TeamEvent({
    required this.seq,
    required this.teamId,
    required this.kind,
    required this.payload,
    required this.createdAt,
    this.sessionId,
    this.taskId,
  });

  factory TeamEvent.fromJson(Map<String, dynamic> json) => TeamEvent(
    seq: _int(json['seq']),
    teamId: _as<String>(json['teamId']) ?? '',
    kind: _as<String>(json['kind']) ?? 'system',
    sessionId: _as<String>(json['sessionId']),
    taskId: _as<String>(json['taskId']),
    payload: json['payload'] is Map ? (json['payload'] as Map).cast<String, dynamic>() : const {},
    createdAt: _int(json['createdAt']),
  );

  final int seq;
  final String teamId;
  final String kind;
  final String? sessionId;
  final String? taskId;
  final Map<String, dynamic> payload;
  final int createdAt;

  String get text => _as<String>(payload['text']) ?? '';
  String? get taskPrompt => _as<String>(payload['prompt']);
  String? get taskCode => _as<String>(payload['taskCode']);
  String? get taskTitle => _as<String>(payload['taskTitle']);
  String? get targetName => _as<String>(payload['targetName']);
  String? get reviewRequestId => _as<String>(payload['reviewRequestId']);
  String? get reviewId => _as<String>(payload['reviewId']);
  String? get reviewMemberSessionId => _as<String>(payload['memberSessionId']);
  String? get completedReviewRequestId => _as<String>(payload['requestId']);

  /// 評價完成事件對應的成員名稱（優先讀 payload.memberName，舊事件從固定文案「统筹评价了「<名稱>」：」提取）。
  String? get reviewMemberName {
    final direct = _as<String>(payload['memberName']);
    if (direct != null && direct.isNotEmpty) return direct;
    if (reviewId == null) return null;
    return _reviewTitlePattern.firstMatch(text)?.group(1);
  }

  List<String> get reviewMembers => [
    for (final raw in payload['members'] as List? ?? const [])
      if (raw is String && raw.isNotEmpty) raw,
  ];
  String? get approvalId => _as<String>(payload['approvalId']);
  String? get approvalTool => _as<String>(payload['tool']);
  String? get approvalSummary => _as<String>(payload['summary']);
  String? get approvalDetail => _as<String>(payload['detail']);
  String? get approvalSessionRule => _as<String>(payload['sessionRule']);

  /// detail 的寫法（`command`、`diff`、`markdown`、`text`；舊的後端沒有）。
  String? get approvalDetailKind => _as<String>(payload['detailKind']);

  /// 回答時要替你在終端選（Codex 的提問）。
  bool get approvalDrive => payload['drive'] == true;

  /// CLI 的提問（Claude Code 的 AskUserQuestion、Codex 的提問）；不是提問時是空的。
  List<ApprovalQuestion> get approvalQuestions => [
    for (final raw in payload['questions'] as List? ?? const [])
      if (raw is Map) ApprovalQuestion.fromJson(raw.cast<String, dynamic>()),
  ];

  /// 這張卡片的請求（照會話頁的 [Approval] 讀，後端投影時帶上 questions、drive、detailKind）：審批卡
  /// 照它決定走哪一條路（logic/approval_flow.dart 的 `approvalPlan`），不是審批卡時是 null。
  Approval? get approval {
    final id = approvalId;
    if (kind != 'approval' || id == null) return null;
    return Approval.fromJson({...payload, 'id': id});
  }

  /// 成員單輪結束的摘要卡帶的修改檔案數（舊的後端沒有此欄位）。
  int? get filesChanged => payload['filesChanged'] is num ? (payload['filesChanged'] as num).toInt() : null;

  /// 檔案數怎麼算：`branch` 是成員 worktree 分支共改動的，`turn` 是這一輪改的。
  String? get filesScope => _as<String>(payload['filesScope']);

  bool get approvalResolved => payload['resolved'] == true;
  String? get approvalDecision => _as<String>(payload['decision']);
  String? get approvalDecisionMessage => _as<String>(payload['decisionMessage']);

  /// 審批收場時後端追加的那一筆（帶 `approvalId` 與 `decision`）：只做增量讀取的裝置靠它把原本的審批卡標成已處理。
  bool get resolvesApproval => kind != 'approval' && approvalId != null && approvalDecision != null;

  /// 自動通知統籌的系統提示（「已通知统筹：…」「统筹未在运行，成员的进展已暂存…」「已暂停自动通知」）：
  /// 只是記錄，不用你處理，「待处理」不算它。
  bool get isLeaderNotice => kind == 'system' && payload['notice'] == true;

  /// 直接送給驗證要求者的送達收據（後端 `verify.rs` 帶 `directVerification: true`，不帶 `notice: true`）：
  /// 與既有的 `verify` 事件重複，團隊時間線與成員卡片不重複顯示，僅供配對會話裡的「验证结果」通知卡片。
  bool get isDirectVerification => kind == 'system' && payload['directVerification'] == true;

  /// 統籌休假／交接生命週期事件。
  bool get isLeaderLeaveEvent =>
      kind == 'leader_handoff_draft_updated' ||
      kind == 'leader_handoff_ready' ||
      kind == 'leader_leave_started' ||
      kind == 'leader_return_requested' ||
      kind == 'leader_returned' ||
      kind == 'leader_leave_failed';

  /// 成員的一則回覆（不含思考與工具步驟）：`payload.key` 是回覆鍵，結論卡的 `replyKey` 指向它。
  bool get isReply => kind == 'reply';
  String? get replyKey => _as<String>(payload[isReply ? 'key' : 'replyKey']);

  /// 任務進行中的進度回報事件（`kind: "task_progress"`，同一任務於時間線上只保留最新一筆）。
  bool get isTaskProgress => kind == 'task_progress';

  /// 驗證事件（`kind: verify`）的工作，payload 跟 `GET /teams/{id}/verify` 的 jobs 同一個格式。
  TeamVerifyJob get verifyJob => TeamVerifyJob.fromJson(payload);

  /// 舊的結論卡被後端截短過（新版後端存全文，先前截到 420 字、以「…」結尾的卡帶 `clipped: true`）。
  bool get clipped => payload['clipped'] == true;

  /// 一輪結束後端自動寫的結論卡（帶 `replyKey`，跟同一段回覆是同一段文字）。
  bool get isConclusion => kind == 'member_update' && payload['autoProjected'] == true;

  /// 看守異常時間線事件（契約第六節 `kind: "team_watchdog"`）。
  bool get isWatchdog => kind == 'team_watchdog';
  String? get incidentId => _as<String>(payload['incidentId']);
  String? get watchdogAttemptId => _as<String>(payload['attemptId']);
  String? get watchdogChange => _as<String>(payload['change']);
  String? get watchdogKind => _as<String>(payload['kind']);
  String? get userNoticeReason => _as<String>(payload['userNoticeReason']);
  TeamAttention? get watchdogAttention => payload['attention'] is Map
      ? TeamAttention.fromJson((payload['attention'] as Map).cast<String, dynamic>())
      : null;
  TeamTaskNoticeRounds? get watchdogNoticeRounds => payload['noticeRounds'] is Map
      ? TeamTaskNoticeRounds.fromJson((payload['noticeRounds'] as Map).cast<String, dynamic>())
      : null;
  bool get watchdogResolved => isWatchdog && (watchdogChange == 'resolved' || payload['attention'] == null);

  TeamEvent withPayload(Map<String, dynamic> nextPayload) => TeamEvent(
    seq: seq,
    teamId: teamId,
    kind: kind,
    sessionId: sessionId,
    taskId: taskId,
    payload: nextPayload,
    createdAt: createdAt,
  );
}

/// 跨分支改動與衝突預檢：單一成員 worktree 分支的狀態。
class TeamBranchChange {
  const TeamBranchChange({
    required this.sessionId,
    required this.displayName,
    required this.agent,
    required this.branch,
    required this.base,
    required this.ahead,
    required this.dirtyCount,
    required this.merged,
    required this.files,
    this.working = false,
  });

  factory TeamBranchChange.fromJson(Map<String, dynamic> json) => TeamBranchChange(
    sessionId: _as<String>(json['sessionId']) ?? '',
    displayName: _as<String>(json['displayName']) ?? '',
    agent: _as<String>(json['agent']) ?? 'claude',
    branch: _as<String>(json['branch']) ?? '',
    base: _as<String>(json['base']) ?? 'main',
    ahead: _int(json['ahead']),
    dirtyCount: _int(json['dirtyCount']),
    merged: json['merged'] == true,
    files: [
      for (final f in json['files'] as List? ?? const [])
        if (f is String) f,
    ],
    working: json['working'] == true,
  );

  final String sessionId;
  final String displayName;
  final String agent;
  final String branch;
  final String base;
  final int ahead;

  /// worktree 裡沒提交的改動（檔案數）：預設的合併不帶這些。
  final int dirtyCount;
  final bool merged;
  final List<String> files;

  /// 成員此刻在工作或等你處理：選了「合并前提交未提交的改动」時合併會跳過它。
  final bool working;

  /// 還有東西沒進 base：沒提交的改動（已合併的分支也算），或還沒合併的提交與改動檔案。
  bool get hasPendingWork => dirtyCount > 0 || (!merged && (ahead > 0 || files.isNotEmpty));
}

class TeamConflictMember {
  const TeamConflictMember({required this.sessionId, required this.displayName, required this.branch});

  factory TeamConflictMember.fromJson(Map<String, dynamic> json) => TeamConflictMember(
    sessionId: _as<String>(json['sessionId']) ?? '',
    displayName: _as<String>(json['displayName']) ?? '',
    branch: _as<String>(json['branch']) ?? '',
  );

  final String sessionId;
  final String displayName;
  final String branch;
}

class TeamFileConflict {
  const TeamFileConflict({required this.file, required this.members});

  factory TeamFileConflict.fromJson(Map<String, dynamic> json) => TeamFileConflict(
    file: _as<String>(json['file']) ?? '',
    members: [
      for (final item in json['members'] as List? ?? const [])
        if (item is Map) TeamConflictMember.fromJson(item.cast<String, dynamic>()),
    ],
  );

  final String file;
  final List<TeamConflictMember> members;
}

class TeamChangesReport {
  const TeamChangesReport({required this.teamId, required this.branches, required this.conflicts});

  factory TeamChangesReport.fromJson(Map<String, dynamic> json) => TeamChangesReport(
    teamId: _as<String>(json['teamId']) ?? '',
    branches: [
      for (final item in json['branches'] as List? ?? const [])
        if (item is Map) TeamBranchChange.fromJson(item.cast<String, dynamic>()),
    ],
    conflicts: [
      for (final item in json['conflicts'] as List? ?? const [])
        if (item is Map) TeamFileConflict.fromJson(item.cast<String, dynamic>()),
    ],
  );

  final String teamId;
  final List<TeamBranchChange> branches;
  final List<TeamFileConflict> conflicts;

  List<TeamBranchChange> get unmergedBranches => [
    for (final b in branches)
      if (b.hasPendingWork) b,
  ];
}

class BranchMergeOutcome {
  const BranchMergeOutcome({
    required this.sessionId,
    required this.displayName,
    required this.branch,
    required this.ok,
    this.commit,
    this.commits,
    this.error,
    this.skipped = false,
    this.autoCommitted = false,
    this.uncommitted,
  });

  factory BranchMergeOutcome.fromJson(Map<String, dynamic> json) => BranchMergeOutcome(
    sessionId: _as<String>(json['sessionId']) ?? '',
    displayName: _as<String>(json['displayName']) ?? '',
    branch: _as<String>(json['branch']) ?? '',
    ok: json['ok'] == true,
    commit: _as<String>(json['commit']),
    commits: json['commits'] is num ? (json['commits'] as num).toInt() : null,
    error: _as<String>(json['error']),
    skipped: json['skipped'] == true,
    autoCommitted: json['autoCommitted'] == true,
    uncommitted: json['uncommitted'] is num ? (json['uncommitted'] as num).toInt() : null,
  );

  final String sessionId;
  final String displayName;
  final String branch;
  final bool ok;
  final String? commit;
  final int? commits;
  final String? error;

  /// 選了「先提交」、但成員正在工作或等你處理：沒提交也沒合併。
  final bool skipped;

  /// 合併前替你提交了 worktree 裡沒提交的改動。
  final bool autoCommitted;

  /// 沒選「先提交」：worktree 裡還有這麼多沒提交的改動沒合併進去。
  final int? uncommitted;
}

/// 合併之後的提示（標題與補充）：合併了幾個、沒合併的原因，沒提交的改動留在 worktree 裡；worktree 照舊保留，歸檔時
/// 清理（合併後不自動刪 worktree）。
({String title, String? note}) mergeResultText(List<BranchMergeOutcome> results) {
  if (results.isEmpty) return (title: '当前没有可合并的分支改动', note: null);
  final merged = results.where((r) => r.ok).toList();
  final failed = results.where((r) => !r.ok).toList();
  final title = failed.isEmpty
      ? '已合并 ${merged.length} 个分支'
      : merged.isEmpty
      ? '${failed.length} 个分支未合并'
      : '已合并 ${merged.length} 个分支，${failed.length} 个未合并';
  final notes = <String>[
    for (final r in failed) '「${r.displayName}」：${r.error ?? '合并失败'}',
    for (final r in merged)
      if (r.uncommitted case final count? when count > 0) '「${r.displayName}」另有 $count 个未提交的改动未合并',
    if (merged.isNotEmpty) 'worktree 已保留，归档团队时可清理已合并的 worktree',
  ];
  return (title: title, note: notes.join('\n'));
}

/// 歸檔時清理的一個 worktree：對應後端 `CleanupItem`。
class TeamCleanupItem {
  const TeamCleanupItem({required this.displayName, required this.branch, this.reason, this.message});

  factory TeamCleanupItem.fromJson(Map<String, dynamic> json) => TeamCleanupItem(
    displayName: _as<String>(json['displayName']) ?? '',
    branch: _as<String>(json['branch']) ?? '',
    reason: _as<String>(json['reason']),
    message: _as<String>(json['message']),
  );

  final String displayName;
  final String branch;

  /// 沒清理的原因：`running`、`dirty`、`unmerged`、`failed`。
  final String? reason;
  final String? message;
}

/// 歸檔時結束會話、清理 worktree 的結果：對應後端 `ArchiveReport`（`PATCH /teams/{id}` 的 `archive`）。
class TeamArchiveReport {
  const TeamArchiveReport({
    this.terminated = const [],
    this.stillRunning = const [],
    this.cleaned = const [],
    this.skipped = const [],
  });

  factory TeamArchiveReport.fromJson(Map<String, dynamic> json) {
    List<String> names(Object? raw) => [
      for (final item in raw as List? ?? const [])
        if (item is String) item,
    ];
    List<TeamCleanupItem> items(Object? raw) => [
      for (final item in raw as List? ?? const [])
        if (item is Map) TeamCleanupItem.fromJson(item.cast<String, dynamic>()),
    ];
    return TeamArchiveReport(
      terminated: names(json['terminated']),
      stillRunning: names(json['stillRunning']),
      cleaned: items(json['cleaned']),
      skipped: items(json['skipped']),
    );
  }

  final List<String> terminated;
  final List<String> stillRunning;
  final List<TeamCleanupItem> cleaned;
  final List<TeamCleanupItem> skipped;
}

/// 「「A」、「B」」。
String _quoted(Iterable<String> names) => names.map((name) => '「$name」').join('、');

/// 歸檔之後的提示（標題與補充）：結束了幾個會話、清理了幾個 worktree，沒清理的寫出是誰、為什麼。
({String title, String? note}) archiveResultText(TeamArchiveReport? report) {
  if (report == null) return (title: '已归档团队', note: null);
  final parts = <String>[
    if (report.terminated.isNotEmpty) '已结束 ${report.terminated.length} 个会话',
    if (report.cleaned.isNotEmpty) '已清理 ${report.cleaned.length} 个已合并的 worktree',
  ];
  final title = parts.isEmpty ? '已归档团队' : '已归档团队，${parts.join('，')}';
  List<String> by(Set<String> reasons) => [
    for (final item in report.skipped)
      if (reasons.contains(item.reason)) item.displayName,
  ];
  final running = by({'running'});
  final kept = by({'dirty', 'unmerged'});
  final failed = by({'failed'});
  final notes = <String>[
    if (report.stillRunning.isNotEmpty) '${_quoted(report.stillRunning)}的会话尚未结束',
    if (running.isNotEmpty) '${_quoted(running)}的 CLI 仍在运行，worktree 未清理',
    if (kept.isNotEmpty) '${_quoted(kept)}的分支尚未合并或有未提交的改动，已保留',
    if (failed.isNotEmpty) '${_quoted(failed)}的 worktree 未能删除',
  ];
  return (title: title, note: notes.isEmpty ? null : notes.join('\n'));
}

/// 「结束全部会话并归档」的確認文字：照實寫出會結束哪些成員的會話、清理哪些已合併的分支。
/// [changes] 是「分支改动」讀到的（還沒讀到時是 null，寫「正在读取分支状态…」，讀不到時寫 [changesError]）；
/// [cleanup] 是「自动清理已合并的 worktree 分支」有沒有打開。
String archiveConfirmText(
  TeamSummary summary,
  TeamChangesReport? changes, {
  required bool cleanup,
  String? changesError,
}) {
  final running = [
    for (final member in summary.members)
      if (!member.isStandby && member.status == 'running') member.displayName,
  ];
  final lines = <String>[running.isEmpty ? '当前没有运行中的成员会话。' : '将结束 ${running.length} 名成员的会话：${running.join('、')}。'];
  if (cleanup) {
    if (changes == null) {
      lines.add(changesError == null ? '正在读取分支状态…' : '未能读取分支状态：$changesError。只删除已合并且没有未提交改动的分支。');
    } else {
      final cleanable = [
        for (final branch in changes.branches)
          if (branch.merged && branch.dirtyCount == 0) '${branch.branch}（${branch.displayName}）',
      ];
      lines.add(cleanable.isEmpty ? '没有可清理的已合并分支。' : '将删除已合并的 worktree 及其分支：${cleanable.join('、')}。');
      lines.add('尚未合并或有未提交改动的分支会保留。');
    }
  }
  lines.add('团队归档后不再显示，成员会话保留在侧栏中，可随时恢复。');
  return lines.join('\n');
}

class TeamDetail {
  const TeamDetail({
    required this.summary,
    required this.tasks,
    required this.events,
    this.hasOlder = false,
    this.hasMore = false,
    this.slim,
  });

  factory TeamDetail.fromJson(Map<String, dynamic> json, {String? server}) => TeamDetail(
    summary: TeamSummary.fromJson(json, server: server),
    tasks: _taskList(json['tasks']),
    slim: json['slim'] == true ? TeamSlimTasks.fromJson(json) : null,
    events: [
      for (final item in json['events'] as List? ?? const [])
        if (item is Map) TeamEvent.fromJson(item.cast<String, dynamic>()),
    ],
    hasOlder: json['hasOlder'] == true,
    hasMore: json['hasMore'] == true,
  );

  final TeamSummary summary;
  final List<TeamTask> tasks;
  final List<TeamEvent> events;

  /// 這一頁之前還有更早的事件（打開團隊、往前翻時）。
  final bool hasOlder;

  /// 增量讀取拿滿一頁、後面還有：接著從這一頁最後一筆往後讀。
  final bool hasMore;

  /// 精簡的詳情（請求帶 `slim=1`，後端看得懂時）：[tasks] 只有未結束的，還可能只有變動的那幾項。null 是舊的執行內核給的全部任務。
  final TeamSlimTasks? slim;
}

List<TeamTask> _taskList(Object? raw) => [
  for (final item in raw as List? ?? const [])
    if (item is Map) TeamTask.fromJson(item.cast<String, dynamic>()),
];

/// 精簡詳情裡跟任務有關的欄位（server/src/teams/detail.rs）。
class TeamSlimTasks {
  const TeamSlimTasks({
    required this.delta,
    required this.rev,
    required this.ids,
    required this.refs,
    required this.done,
    required this.cancelled,
    required this.batches,
  });

  factory TeamSlimTasks.fromJson(Map<String, dynamic> json) {
    final ended = json['endedCounts'] is Map ? json['endedCounts'] as Map : const {};
    return TeamSlimTasks(
      delta: json['tasksDelta'] == true,
      rev: _as<String>(json['tasksRev']) ?? '',
      ids: [
        for (final id in json['taskIds'] as List? ?? const [])
          if (id is String) id,
      ],
      refs: _taskList(json['taskRefs']),
      done: _int(ended['done']),
      cancelled: _int(ended['cancelled']),
      batches: {
        if (json['batchTasks'] case final Map raw)
          for (final MapEntry(:key, :value) in raw.entries)
            if (value is Map) '$key': (done: _int(value['done']), total: _int(value['total'])),
      },
    );
  }

  /// `tasks` 只含跟標記不同的；false 時是全部未結束的，整份取代。
  final bool delta;

  /// 這一份的版本標記，下次原樣帶回，不解讀。
  final String rev;

  /// 未結束任務的完整清單（由舊到新）：手上有、這裡沒有的就是已結束。
  final List<String> ids;

  /// 已結束任務的對照（這一頁事件提到的、剛結束的）：只有編號、名稱、狀態、負責人與時間。
  final List<TeamTask> refs;

  /// 已完成、已取消的任務總數。
  final int done;
  final int cancelled;

  /// 開著的批次的進度（不含已取消）。
  final Map<String, ({int done, int total})> batches;
}

/// 時間線的一頁（請求帶 `eventsOnly=1`）；舊的執行內核照舊回整份詳情，多的欄位不看。
class TeamEventPage {
  const TeamEventPage({required this.events, required this.refs, required this.hasOlder, required this.hasMore});

  factory TeamEventPage.fromJson(Map<String, dynamic> json) => TeamEventPage(
    events: [
      for (final item in json['events'] as List? ?? const [])
        if (item is Map) TeamEvent.fromJson(item.cast<String, dynamic>()),
    ],
    refs: _taskList(json['taskRefs']),
    hasOlder: json['hasOlder'] == true,
    hasMore: json['hasMore'] == true,
  );

  final List<TeamEvent> events;
  final List<TeamTask> refs;
  final bool hasOlder;
  final bool hasMore;
}

/// 已結束任務的一頁（`GET /teams/{id}/tasks`，由新到舊）。
class TeamTaskPage {
  const TeamTaskPage({required this.tasks, required this.batches, required this.total, this.next});

  factory TeamTaskPage.fromJson(Map<String, dynamic> json) => TeamTaskPage(
    tasks: _taskList(json['tasks']),
    batches: [
      for (final item in json['batches'] as List? ?? const [])
        if (item is Map) TeamBatch.fromJson(item.cast<String, dynamic>()),
    ],
    total: _int(json['total']),
    next: _as<String>(json['next']),
  );

  final List<TeamTask> tasks;

  /// 這一頁任務所屬的批次。
  final List<TeamBatch> batches;

  /// 符合條件的總數（不只這一頁）。
  final int total;

  /// 下一頁的位置；沒有下一頁是 null。
  final String? next;
}

/// 後端一次給的時間線筆數（server/src/teams.rs 的 `EVENT_PAGE`）：舊的後端不回 `hasMore`，增量讀取拿滿這麼多筆也接著讀。
const teamEventPage = 200;

/// 把審批收場的事件套到原本的審批卡上：卡片標成已處理，帶上決定與說明（別台裝置處理過的審批，只做增量讀取時也看得到）。
List<TeamEvent> applyApprovalResolutions(List<TeamEvent> events) {
  final resolutions = <String, TeamEvent>{
    for (final event in events)
      if (event.resolvesApproval) event.approvalId!: event,
  };
  if (resolutions.isEmpty) return events;
  return [
    for (final event in events)
      if (event.kind == 'approval' && !event.approvalResolved && resolutions[event.approvalId] != null)
        event.withPayload({
          ...event.payload,
          'resolved': true,
          'decision': resolutions[event.approvalId]!.approvalDecision,
          'decisionMessage': ?resolutions[event.approvalId]!.approvalDecisionMessage,
        })
      else
        event,
  ];
}

/// 記憶體內保留的團隊動態上限（增量更新超過時裁去最舊的部分；使用者主動往前翻頁時保留剛翻出的舊頁）。
const maxTeamEvents = 2000;

/// 併入新讀到的事件（增量讀取或往前翻的一頁）：照序號排、同一筆只留新讀到的那份，再套上審批的結果。
List<TeamEvent> mergeTeamEvents(List<TeamEvent> current, List<TeamEvent> incoming, {int limit = maxTeamEvents}) {
  if (incoming.isEmpty) return current;
  final pagingOlder = current.isNotEmpty && incoming.every((event) => event.seq < current.first.seq);
  final bySeq = <int, TeamEvent>{for (final event in current) event.seq: event};
  for (final event in incoming) {
    final known = bySeq[event.seq];
    // 手上的已標成已處理（例如剛在這台按下）而讀到的尚未標記：保留手上的。
    bySeq[event.seq] = known != null && known.approvalResolved && !event.approvalResolved ? known : event;
  }
  final merged = bySeq.values.toList()..sort((a, b) => a.seq.compareTo(b.seq));
  final resolved = latestTaskProgressOnly(applyApprovalResolutions(merged));
  if (!pagingOlder && limit > 0 && resolved.length > limit) {
    return resolved.sublist(resolved.length - limit);
  }
  return resolved;
}

/// 任務狀態的使用者可見標籤（任務卡的卡頭照任務自己的狀態寫，不照成員現在的狀態）。
String taskStatusLabel(String status) => switch (status) {
  'running' => '进行中',
  'waiting_approval' => '等你批准',
  'blocked' => '已暂停',
  'done' => '已完成',
  'pending' => '待开始',
  'cancelled' => '已取消',
  _ => status,
};

/// 可以「不再处理」的任務狀態（後端 `cancel` 接受的：已暫停、待開始、執行中、等你批准；執行中與等你批准時後端先停下成員這一輪）。
bool taskCancellable(String status) =>
    status == 'blocked' || status == 'pending' || status == 'running' || status == 'waiting_approval';

/// 檢查器的任務清單：已取消的收在最下面一組，其餘照原本的順序。
({List<TeamTask> open, List<TeamTask> cancelled}) splitCancelledTasks(List<TeamTask> tasks) => (
  open: [
    for (final task in tasks)
      if (task.status != 'cancelled') task,
  ],
  cancelled: [
    for (final task in tasks)
      if (task.status == 'cancelled') task,
  ],
);

final _codeNumber = RegExp(r'(\d+)\D*$');

int? _taskNumber(TeamTask task) => int.tryParse(_codeNumber.firstMatch(task.code)?.group(1) ?? '');

/// 任務的先後：`createdAt` 小的在前，時間相同時編號（`T12` 的 12）小的在前，編號沒有數字時照字串排。
int compareTeamTasks(TeamTask a, TeamTask b) {
  final time = a.createdAt.compareTo(b.createdAt);
  if (time != 0) return time;
  final (x, y) = (_taskNumber(a), _taskNumber(b));
  if (x != null && y != null && x != y) return x.compareTo(y);
  return a.code.compareTo(b.code);
}

/// 任務照從新到舊排，方便優先看到近期任務。後端與 `team status` 照舊由舊到新，只有頁面這樣排。
List<TeamTask> teamTasksNewestFirst(Iterable<TeamTask> tasks) => [...tasks]..sort((a, b) => compareTeamTasks(b, a));

/// 頁頂「任务 x/y」與檢查器標題的完成數與總數（不算已取消的）：一律取後端算好的，手上的任務不含尚未讀到的已結束任務。
({int done, int total}) teamTaskProgress(TeamStats stats) => (done: stats.doneTasks, total: stats.totalTasks);

/// 這台後端有沒有「不再处理」（`POST /teams/{id}/tasks/{task_id}/cancel`）：`/info` 的 capabilities 帶 `teamTaskCancel`，
/// 或手上已有已取消的任務、`task_cancelled` 事件。舊的後端沒有這個接口，按鈕不出現。
bool teamCancelSupported(Map<String, dynamic> capabilities, List<TeamTask> tasks, List<TeamEvent> events) =>
    capabilities['teamTaskCancel'] == true ||
    tasks.any((task) => task.status == 'cancelled') ||
    events.any((event) => event.kind == 'task_cancelled');

/// 這台後端是否在送訊息給統籌時檢查統籌會話的輸入權（`/info` 的 `capabilities.teamLeaderControl`）。
bool teamLeaderControlSupported(Map<String, dynamic> capabilities) => capabilities['teamLeaderControl'] == true;

/// 這台後端是否支援團隊看守與四個看守動作接口（`/info` 的 `capabilities.teamWatchdog`；缺省或 false 時不顯示看守介面）。
bool teamWatchdogSupported(Map<String, dynamic> capabilities) => capabilities['teamWatchdog'] == true;

/// 這台後端是否支援成員單獨評價原統籌與臨時統籌（`/info` 的 `capabilities.teamLeaderReviews`）。
bool teamLeaderReviewsSupported(Map<String, dynamic> capabilities) => capabilities['teamLeaderReviews'] == true;

/// 這台後端是否支援評價後的私人反思訪談與反思記錄（`/info` 的 `capabilities.teamReviewInterviews`）。
bool teamReviewInterviewsSupported(Map<String, dynamic> capabilities) => capabilities['teamReviewInterviews'] == true;

/// 團隊設定的異常提醒期限檔位（契約第六節：`standard` 與 `relaxed`）。
const teamWatchdogProfiles = <({String id, String label, String detail})>[
  (id: 'standard', label: '标准', detail: '60 秒未开始 · 15 分钟无进展'),
  (id: 'relaxed', label: '宽松', detail: '120 秒未开始 · 30 分钟无进展'),
];

/// 異常提醒檔位的固定說明文字。
const teamWatchdogProfileNote = '标准：60 秒未开始、15 分钟无进展；宽松：120 秒未开始、30 分钟无进展。超过期限只发出提醒，不自动重新发送。';

/// 看守異常的標題（契約第六節表格固定文案，未知枚舉回傳通用「需要关注」）。
String attentionTitle(TeamAttention attention, {int? now}) {
  return switch (attention.kind) {
    'roundLimit' => '已暂停 · 已达 3 轮',
    'awaitingApproval' => '等待你批准',
    'exited' => '会话已退出，未汇报',
    'disconnected' => '连接中断，状态待确认',
    'sleeping' => '成员已休眠，未汇报',
    'noConclusion' => '已停止，未汇报',
    'notStarted' => '未开始',
    'sendFailed' => '任务消息未能送达',
    'awaitingAnswer' => '等待回答',
    'awaitingInstruction' => '已汇报进度，等待指示',
    'noProgress' => () {
      final nowMs = now ?? clock.now().millisecondsSinceEpoch;
      final anchor = attention.lastProgressAt ?? attention.since;
      final mins = anchor > 0 && nowMs > anchor ? (nowMs - anchor) ~/ 60000 : 0;
      return '$mins 分钟无进展';
    }(),
    _ => '需要关注',
  };
}

/// 看守異常的單行完整狀態文案（含標題與補充說明；`notStarted` 僅在已知 [deliveredAt] 時計算已發送分鐘數，不以 `since` 推算）。
String attentionSummaryText(TeamAttention attention, {int? now, int? deliveredAt}) {
  final nowMs = now ?? clock.now().millisecondsSinceEpoch;
  final title = attentionTitle(attention, now: nowMs);
  final reason = attention.reason.trim();
  if (attention.kind == 'notStarted') {
    if (reason.contains('已发送')) return '$title · $reason';
    final tail = reason.isEmpty ? '尚未确认接手' : reason;
    if (deliveredAt != null && deliveredAt > 0) {
      final mins = math.max(1, math.max(0, nowMs - deliveredAt) ~/ 60000);
      return '$title · 已发送 $mins 分钟，$tail';
    }
    return '$title · $tail';
  }
  if (reason.isNotEmpty && reason != title) return '$title · $reason';
  return title;
}

/// 解析時間線單張 `team_watchdog` 事件卡自己對應的未解除事故（契約第六節：只有 `task.attention?.id == event.incidentId`
/// 時才採用任務上的最新快照，其餘一律顯示該事件自己的事故；已解除、任務已完成／已取消或 `task.attention == null` 時回傳 null）。
TeamAttention? resolveWatchdogEventAttention(TeamEvent event, TeamTask? task) {
  if (!event.isWatchdog || event.watchdogResolved) return null;
  if (task != null && (task.status == 'done' || task.status == 'cancelled' || task.attention == null)) {
    return null;
  }
  final taskAtt = task?.attention;
  if (taskAtt != null && event.incidentId != null && event.incidentId!.isNotEmpty && taskAtt.id == event.incidentId) {
    return taskAtt;
  }
  return event.watchdogAttention;
}

/// 此看守事故給統籌的通知投遞狀態說明（契約第六節 `deliveryState`；`none` 時為 null）。
String? attentionDeliveryText(String deliveryState) => switch (deliveryState) {
  'pending' => '等待汇总后通知统筹',
  'queued' => '通知已加入统筹队列',
  'written' => '通知已写入统筹终端，待确认接手',
  'acknowledged' => '已通知统筹',
  'unavailable' => '未能通知统筹',
  _ => null,
};

/// 看守動作按鈕文字（契約第六節）。
String watchdogActionLabel(String action) => switch (action) {
  'viewLastReply' => '查看最后回复',
  'resend' => '重新发送',
  'remind' => '提醒成员',
  'reassign' => '转派',
  'viewApproval' => '查看审批',
  _ => action,
};

/// 團隊級統籌通知阻擋橫條資訊（契約第三、四、六節；正常空閒或工作中未滿 10 秒時為 null）。
typedef LeaderWatchdogBanner = ({
  String title,
  String? detail,
  bool critical,
  bool canWakeLeader,
  bool canInspectMembers,
  bool canInspectQueue,
});

LeaderWatchdogBanner? leaderWatchdogBannerInfo(TeamWatchdogSummary? watchdog, {int? now}) {
  if (watchdog == null) return null;
  final reason = watchdog.leaderBlockReason;
  if (reason == null || reason.isEmpty) return null;
  final count = watchdog.pendingLeaderNotices;
  if (count <= 0) return null;
  final nowMs = now ?? clock.now().millisecondsSinceEpoch;
  final waitedMs = watchdog.oldestPendingAt != null && watchdog.oldestPendingAt! > 0
      ? math.max(0, nowMs - watchdog.oldestPendingAt!)
      : 0;
  final parts = <String>[
    '共 $count 条待送通知',
    if (waitedMs >= 60000) '最早等待 ${waitedMs ~/ 60000} 分钟' else if (waitedMs >= 10000) '已等待 ${waitedMs ~/ 1000} 秒',
  ];
  final detail = parts.join(' · ');
  return switch (reason) {
    'offline' => (
      title: '统筹未运行，通知已暂存',
      detail: detail,
      critical: true,
      canWakeLeader: true,
      canInspectMembers: false,
      canInspectQueue: false,
    ),
    'sleeping' => (
      title: '统筹休眠中，正在唤醒并发送通知',
      detail: detail,
      critical: false,
      canWakeLeader: true,
      canInspectMembers: false,
      canInspectQueue: false,
    ),
    'missing' => (
      title: '尚未设置统筹，通知已暂存',
      detail: detail,
      critical: true,
      canWakeLeader: false,
      canInspectMembers: true,
      canInspectQueue: false,
    ),
    'queueFailed' => (
      title: '统筹队列发送失败，通知已暂存',
      detail: detail,
      critical: true,
      canWakeLeader: false,
      canInspectMembers: false,
      canInspectQueue: true,
    ),
    'approval' => (
      title: '统筹正在等待批准，通知暂缓发送',
      detail: detail,
      critical: false,
      canWakeLeader: false,
      canInspectMembers: false,
      canInspectQueue: true,
    ),
    'handoff' => (
      title: '统筹正在交接输入权，通知暂缓发送',
      detail: detail,
      critical: false,
      canWakeLeader: false,
      canInspectMembers: false,
      canInspectQueue: true,
    ),
    'busy' when waitedMs >= 10000 => (
      title: '统筹正在工作，通知排队等待发送',
      detail: detail,
      critical: false,
      canWakeLeader: false,
      canInspectMembers: false,
      canInspectQueue: false,
    ),
    'unknown' => (
      title: '通知暂未送达统筹，状态待确认',
      detail: detail,
      critical: false,
      canWakeLeader: false,
      canInspectMembers: false,
      canInspectQueue: true,
    ),
    'disabled' => (
      title: '自动通知统筹已关闭',
      detail: detail,
      critical: false,
      canWakeLeader: false,
      canInspectMembers: false,
      canInspectQueue: false,
    ),
    _ => null,
  };
}

/// 時間線上的 `task_progress` 事件按 `taskId` 合併：同一任務只保留最大 `seq` 的最新一筆。
/// 後端會刪除同任務舊進度事件，但頁面開著增量同步時收不到刪除通知，故前端依 `taskId` 去重；
/// 沒有重複時直接回傳原列表，避免每次 build 重複配置新陣列。
List<TeamEvent> latestTaskProgressOnly(List<TeamEvent> events) {
  final latest = <String, int>{};
  var hasDuplicate = false;
  for (final event in events) {
    if (!event.isTaskProgress) continue;
    final id = event.taskId;
    if (id == null || id.isEmpty) continue;
    final prev = latest[id];
    if (prev != null) {
      hasDuplicate = true;
      if (prev < event.seq) latest[id] = event.seq;
    } else {
      latest[id] = event.seq;
    }
  }
  if (!hasDuplicate) return events;
  return [
    for (final event in events)
      if (!event.isTaskProgress || (event.taskId?.isEmpty ?? true) || latest[event.taskId] == event.seq) event,
  ];
}

/// 任務是否顯示最新進度：僅未結束且非待派（非 `done`／`cancelled`／`pending`）的任務顯示，
/// 且回報時間不得早於本次派送時間（改派／重試後在新負責人首次回報前不顯示上一位負責人的進度；
/// 未帶 `deliveredAt` 的舊任務照舊顯示）。
bool taskShowsLatestProgress(TeamTask? task) {
  if (task == null) return false;
  final progress = task.latestProgress;
  if (progress == null || progress.text.trim().isEmpty) return false;
  if (task.status == 'done' || task.status == 'cancelled' || task.status == 'pending') return false;
  final deliveredAt = task.deliveredAt;
  if (deliveredAt != null && deliveredAt > 0 && progress.at < deliveredAt) return false;
  return true;
}

/// 將多行進度或摘要壓成單行空白分隔，供卡片與成員詳情精簡呈現。
String singleLineTaskSummary(String text) => text.replaceAll(RegExp(r'\s+'), ' ').trim();

/// 「最新进度 08:11」前綴標籤；無有效時間戳時為「最新进度」。
String taskLatestProgressLabel(TeamTaskProgress progress, {DateTime? now}) {
  if (progress.at <= 0) return '最新进度';
  return '最新进度 ${verifyTimeText(progress.at, now: now ?? clock.now())}';
}

/// 「交接档最后更新 08:11」前綴標籤；無有效修改時間時為「交接档」。
String taskHandoffLabel(TeamTaskHandoff handoff, {DateTime? now}) {
  if (handoff.modifiedAt <= 0) return '交接档';
  return '交接档最后更新 ${verifyTimeText(handoff.modifiedAt, now: now ?? clock.now())}';
}

/// 時間線上的 `team_watchdog` 事件按 `incidentId` 合併：同一事故只保留最大 `seq` 的最新一筆（契約第六節）。
List<TeamEvent> latestWatchdogOnly(List<TeamEvent> events) {
  final latest = <String, int>{};
  for (final event in events) {
    if (!event.isWatchdog) continue;
    final id = event.incidentId;
    if (id == null || id.isEmpty) continue;
    if ((latest[id] ?? -1) < event.seq) latest[id] = event.seq;
  }
  if (latest.isEmpty) return events;
  return [
    for (final event in events)
      if (!event.isWatchdog || (event.incidentId?.isEmpty ?? true) || latest[event.incidentId] == event.seq) event,
  ];
}

/// 彙整目前所有未解決的看守異常（按 `incidentId` 去重，保留同一任務的多件未解除事故，排除已完成或已取消任務；舊後端回傳空清單）。
List<TeamAttention> unresolvedWatchdogAttentions(
  List<TeamEvent> events,
  Map<String, TeamTask> tasks, {
  bool watchdogEnabled = false,
}) {
  if (!watchdogEnabled) return const [];
  final byKey = <String, TeamAttention>{};
  for (final task in tasks.values) {
    if (task.status == 'done' || task.status == 'cancelled') continue;
    final att = task.attention;
    if (att == null) continue;
    final key = att.id.isNotEmpty ? 'inc:${att.id}' : 'task:${task.id}';
    byKey[key] = att;
  }
  for (final event in latestWatchdogOnly(events)) {
    final tid = event.taskId ?? event.watchdogAttention?.taskId;
    final knownTask = (tid != null && tid.isNotEmpty) ? tasks[tid] : null;
    final att = resolveWatchdogEventAttention(event, knownTask);
    if (att == null) continue;
    final key = att.id.isNotEmpty
        ? 'inc:${att.id}'
        : (event.incidentId != null && event.incidentId!.isNotEmpty ? 'inc:${event.incidentId}' : 'seq:${event.seq}');
    byKey.putIfAbsent(key, () => att);
  }
  return byKey.values.toList();
}

/// 判斷一筆暫停／恢復事件（`task_blocked`／`recovery`）是否已由看守異常框展示而無須重複顯示舊暫停卡：
/// - 若暫停事件帶有 `incidentId`，僅當該 `incidentId` 存在於未解除看守事故集合時才收起；
/// - 若暫停事件未帶 `incidentId`，僅在任務目前為 `blocked` 且該任務有未解除的 `roundLimit` 事故時收起（後端未填 `incidentId` 的退路）；
/// - 其餘一般暫停（額度用完、成員受阻、手動暫停）一律保留原暫停卡，不因同任務另有 `exited`／`disconnected` 等事故而收掉。
bool isPauseCoveredByWatchdog({
  required String? pauseIncidentId,
  required String? taskStatus,
  required Set<String> watchdogIncidentIds,
  required bool hasRoundLimitOnTask,
}) {
  if (pauseIncidentId != null && pauseIncidentId.isNotEmpty) {
    return watchdogIncidentIds.contains(pauseIncidentId);
  }
  return taskStatus == 'blocked' && hasRoundLimitOnTask;
}

/// 「不再处理」的提示（後端的時間線另寫「已取消任务 T04，不再处理」）。
String taskCancelledToast(TeamTask? task) => task == null || task.code.isEmpty ? '已取消该任务' : '已取消任务 ${task.code}';

/// 還沒解除的看守異常，以及任務現在仍因它而暫停的卡片（序號），已去掉說同一件事的：
/// - 看守的「等待批准」「等待回答」對應的審批（`approvalId` 相同）已經在時間線上、或在 [approvalIds] 裡：只算審批那一件。
///   審批已處理而看守還沒來得及解除時也不算；
/// - 每個任務只看最後一張恢復卡（`recovery`）或暫停卡（`task_blocked`），而且那個任務此刻仍是已暫停；看守已展示的見
///   [isPauseCoveredByWatchdog]；
/// - 同一項任務既已暫停、又有看守異常（會話結束時兩者一起出現）：重試或轉派一次就都解決，照任務只算一件，與後端的
///   `stats.pendingItems` 相同。會話結束的暫停（`recovery`）在看守那一則能重新發送時留看守的；其餘留暫停的，成員寫的原因
///   與重試、轉派、不再處理都在那裡；
/// - 時間線上沒有恢復卡或暫停卡、任務卻已暫停（例如拒絕權限請求時，進行中與排隊中的任務一起暫停）：放在 `tasks`，
///   後端同樣算一件，也要能重試、轉派。
({List<TeamAttention> attentions, Set<int> pauses, List<TeamTask> tasks}) teamOpenIssues(
  List<TeamEvent> events,
  Map<String, TeamTask> tasks, {
  bool watchdogEnabled = false,
  Set<String> approvalIds = const {},
}) {
  final known = <String>{
    ...approvalIds,
    for (final event in events)
      if (event.kind == 'approval') ?event.approvalId,
  };
  final attentions = [
    for (final att in unresolvedWatchdogAttentions(events, tasks, watchdogEnabled: watchdogEnabled))
      if (!(att.isWaiting && known.contains(att.approvalId))) att,
  ];
  final incidents = <String>{
    for (final att in attentions)
      if (att.id.isNotEmpty) att.id,
  };
  final roundLimitTasks = <String>{
    for (final att in attentions)
      if (att.kind == 'roundLimit' && att.taskId.isNotEmpty) att.taskId,
  };
  final pauses = <int>{};
  final shown = <String>{};
  final lastPause = <String, TeamEvent>{};
  for (final event in events) {
    if (event.kind != 'recovery' && event.kind != 'task_blocked') continue;
    if (event.taskId case final taskId?) {
      lastPause[taskId] = event;
    } else if (event.incidentId == null || !incidents.contains(event.incidentId)) {
      pauses.add(event.seq);
    }
  }
  for (final MapEntry(key: taskId, value: pause) in lastPause.entries) {
    final status = tasks[taskId]?.status;
    if (status != null && status != 'blocked') continue;
    if (watchdogEnabled &&
        isPauseCoveredByWatchdog(
          pauseIncidentId: pause.incidentId,
          taskStatus: status,
          watchdogIncidentIds: incidents,
          hasRoundLimitOnTask: roundLimitTasks.contains(taskId),
        )) {
      shown.add(taskId);
      continue;
    }
    bool sameTask(TeamAttention att) => att.taskId == taskId;
    if (pause.kind == 'recovery' &&
        attentions.any((att) => sameTask(att) && att.executableActions.contains('resend'))) {
      continue;
    }
    attentions.removeWhere(sameTask);
    shown.add(taskId);
    pauses.add(pause.seq);
  }
  shown.addAll(attentions.map((att) => att.taskId));
  return (
    attentions: attentions,
    pauses: pauses,
    tasks: [
      for (final task in tasks.values)
        if (task.status == 'blocked' && !shown.contains(task.id)) task,
    ],
  );
}

/// 「待处理」裡現在要你處理的卡片序號：還沒決定的審批，加上 [teamOpenIssues] 的暫停與看守異常。
/// 頁頂與篩選膠囊的數字見 [teamPendingCount]／[teamActionCount]。
Set<int> teamActionCards(List<TeamEvent> events, Map<String, TeamTask> tasks, {bool watchdogEnabled = false}) {
  final open = teamOpenIssues(events, tasks, watchdogEnabled: watchdogEnabled);
  final cards = {
    for (final event in events)
      if (event.kind == 'approval' && !event.approvalResolved) event.seq,
    ...open.pauses,
  };
  if (open.attentions.isEmpty) return cards;
  for (final event in latestWatchdogOnly(events)) {
    if (!event.isWatchdog) continue;
    final tid = event.taskId ?? event.watchdogAttention?.taskId;
    final att = resolveWatchdogEventAttention(event, (tid != null && tid.isNotEmpty) ? tasks[tid] : null);
    if (att != null && open.attentions.contains(att)) cards.add(event.seq);
  }
  return cards;
}

/// 「待处理」的數目：見 [teamActionCards]。
int teamActionCount(List<TeamEvent> events, Map<String, TeamTask> tasks) => teamActionCards(events, tasks).length;

/// 團隊完整的「待处理」數目（啟用看守時計入未解決的看守事故與統籌無法接收通知，照 [teamOpenIssues] 去重；
/// 傳入 [sessions] 時一併計入成員會話快照的啟動提示、終端等待與未入時間線審批，與置頂提醒及底部待處理卡片同源一致）。
int teamPendingCount(
  List<TeamEvent> events,
  Map<String, TeamTask> tasks, {
  TeamSummary? summary,
  bool watchdogEnabled = false,
  List<Session> sessions = const [],
  String? screenSessionId,
  int? nowMs,
  bool includeSessionApprovals = true,
  Map<String, AnsweredWait> answeredWaits = const {},
  Set<String> answeredApprovalIds = const {},
  Map<String, int> localWaitFirstSeenMs = const {},
}) {
  final waitings = summary != null && sessions.isNotEmpty
      ? teamMemberSessionWaitings(
          summary: summary,
          sessions: sessions,
          events: events,
          tasks: tasks,
          watchdogEnabled: watchdogEnabled,
          screenSessionId: screenSessionId,
          nowMs: nowMs,
          includeSessionApprovals: includeSessionApprovals,
          answeredWaits: answeredWaits,
          answeredApprovalIds: answeredApprovalIds,
          localWaitFirstSeenMs: localWaitFirstSeenMs,
        )
      : const <TeamPendingItem>[];
  final open = teamOpenIssues(
    events,
    tasks,
    watchdogEnabled: watchdogEnabled,
    approvalIds: {...answeredApprovalIds, for (final item in waitings) ?item.approval?.id},
  );
  final approvals = events.where((event) => event.kind == 'approval' && !event.approvalResolved).length;
  final leaderBlocked = watchdogEnabled && (summary?.watchdog?.isLeaderUnavailable ?? false) ? 1 : 0;
  return approvals + open.pauses.length + open.tasks.length + open.attentions.length + leaderBlocked + waitings.length;
}

/// 面板「需要处理」照來源直接分好的三樣：
/// - `approvals`：事件寫了任務 ID 的未處理審批，以及執行中任務成員的會話等待（啟動提示／終端等待／未入時間線審批），照任務計數；
/// - `members`：沒寫任務的成員審批與無執行中任務成員的會話等待，照會話 ID 計數，面板照成員分列；
/// - `leader`：統籌席位沒寫任務的審批與會話等待，加上統籌無法接收通知（看守啟用時）。
///
/// 按來源直接拆分可避免以差額反推時把成員審批誤算成統籌項目。
/// 後端只在成員正在做任務時寫上任務（`turn_task`）；沒寫的是直接 @ 成員聊天、或手上只有排隊中與已暫停的任務，前端不自行
/// 推斷歸屬，避免在尚未送達或已暫停的任務上誤寫「等待你批准」。
typedef TeamPendingParts = ({Map<String, int> approvals, Map<String, int> members, int leader});

TeamPendingParts teamPendingParts(
  List<TeamEvent> events,
  Map<String, TeamTask> tasks, {
  TeamSummary? summary,
  bool watchdogEnabled = false,
  List<Session> sessions = const [],
  String? screenSessionId,
  int? nowMs,
  bool includeSessionApprovals = true,
  Map<String, AnsweredWait> answeredWaits = const {},
  Set<String> answeredApprovalIds = const {},
  Map<String, int> localWaitFirstSeenMs = const {},
}) {
  final approvals = <String, int>{};
  final members = <String, int>{};
  var leader = 0;
  for (final event in events) {
    if (event.kind != 'approval' || event.approvalResolved) continue;
    final taskId = event.taskId;
    final sessionId = event.sessionId;
    if (taskId != null && taskId.isNotEmpty) {
      approvals[taskId] = (approvals[taskId] ?? 0) + 1;
    } else if (summary?.isLeadershipSession(sessionId) ?? false) {
      leader++;
    } else if (sessionId != null && sessionId.isNotEmpty) {
      members[sessionId] = (members[sessionId] ?? 0) + 1;
    }
  }
  if (summary != null && sessions.isNotEmpty) {
    final extra = teamMemberSessionWaitings(
      summary: summary,
      sessions: sessions,
      events: events,
      tasks: tasks,
      watchdogEnabled: watchdogEnabled,
      screenSessionId: screenSessionId,
      nowMs: nowMs,
      includeSessionApprovals: includeSessionApprovals,
      answeredWaits: answeredWaits,
      answeredApprovalIds: answeredApprovalIds,
      localWaitFirstSeenMs: localWaitFirstSeenMs,
    );
    for (final item in extra) {
      final taskId = item.taskId;
      final sessionId = item.sessionId;
      if (taskId != null && taskId.isNotEmpty) {
        approvals[taskId] = (approvals[taskId] ?? 0) + 1;
      } else if (summary.isLeadershipSession(sessionId)) {
        leader++;
      } else if (sessionId != null && sessionId.isNotEmpty) {
        members[sessionId] = (members[sessionId] ?? 0) + 1;
      }
    }
  }
  if (watchdogEnabled && (summary?.watchdog?.isLeaderUnavailable ?? false)) leader++;
  return (approvals: approvals, members: members, leader: leader);
}

/// 成員結論卡寫的修改檔案數（規格第 3.3 節第 2 點）：在 worktree 裡的照分支算，在專案目錄裡的照這一輪算；
/// 沒有或是 0 時不寫。
String? teamFilesLabel(TeamEvent event) {
  final count = event.filesChanged;
  if (count == null || count <= 0) return null;
  return event.filesScope == 'branch' ? '分支共改动 $count 个文件' : '本轮改动 $count 个文件';
}

/// 每個任務最後一張卡片的序號：「停止」、恢復列只放在這一張上，避免舊任務的卡片也出現這些按鈕。
/// 系統提示、你的訊息、審批卡、驗證與看守卡（含負序號補項）不放任務恢復列，不算在內。
///
/// 給了 [tasks] 時只算現在負責人的卡片：轉派之後原負責人最後那張卡不再出現「停止」，
/// 新負責人有了卡片才放在那一張上（轉派寫的是系統提示，不算卡片）。
Map<String, int> latestTaskCards(List<TeamEvent> events, [Map<String, TeamTask> tasks = const {}]) => {
  for (final event in events)
    if (event.seq >= 0 &&
        event.taskId != null &&
        event.kind != 'system' &&
        event.kind != 'user_msg' &&
        event.kind != 'approval' &&
        event.kind != 'verify' &&
        event.kind != 'team_watchdog' &&
        switch (tasks[event.taskId]?.assigneeSessionId) {
          final assignee? => event.sessionId == null || event.sessionId == assignee,
          null => true,
        })
      event.taskId!: event.seq,
};

/// 新建團隊草稿裡的一位成員設定。
class TeamDraftMember {
  const TeamDraftMember({
    required this.displayName,
    required this.agent,
    this.role = 'member',
    this.useWorktree = true,
    this.start = startDefaults,
    this.profile,
    this.args = const [],
    this.rolePrompt = '',
  });

  final String displayName;
  final String agent;
  final String role;
  final bool useWorktree;

  /// 角色說明（空的是不設定）：建立團隊、添加成員時一起送（`members[].rolePrompt`、`rolePrompt`）。
  final String rolePrompt;

  /// 開始時的審批模式、模型、思考強度與速度（與新會話頁共用 [StartOptions]）。
  final StartOptions start;

  /// 指定配置 ID（設定 → Agent 的多組配置；未指定時為 null）。
  final String? profile;

  /// 額外或直接指定的啟動參數；[toJson] 會把 [start] 轉成的參數與其合併送給後端。
  final List<String> args;

  /// 實際送給後端 `members[].args` 的啟動參數清單。
  List<String> get effectiveArgs => [...startArgs(agent, start), ...args];

  TeamDraftMember copyWith({
    String? displayName,
    String? agent,
    String? role,
    bool? useWorktree,
    StartOptions? start,
    String? profile,
    bool clearProfile = false,
    List<String>? args,
    String? rolePrompt,
  }) {
    final nextAgent = agent ?? this.agent;
    final switched = nextAgent != this.agent;
    return TeamDraftMember(
      displayName: displayName ?? this.displayName,
      agent: nextAgent,
      role: role ?? this.role,
      useWorktree: useWorktree ?? this.useWorktree,
      // 換 CLI 時審批模式、模型、思考強度、速度與配置一律回到預設。
      start: start ?? (switched ? startDefaults : this.start),
      profile: clearProfile || switched ? null : (profile ?? this.profile),
      args: args ?? (switched ? const [] : this.args),
      // 角色說明跟 CLI 無關：換 CLI 時照舊保留。
      rolePrompt: rolePrompt ?? this.rolePrompt,
    );
  }

  int? resolvedContextWindow([Map<String, int> defaultContextWindows = const {}]) {
    final explicit = start.contextWindow;
    if (explicit != null && explicit > 0) return explicit;
    if (agent == 'agy') {
      final fallback = defaultContextWindows['agy'];
      if (fallback != null && fallback > 0) return fallback;
    }
    return null;
  }

  Map<String, Object?> toJson({Map<String, int> defaultContextWindows = const {}}) {
    final launchArgs = effectiveArgs;
    final chosenProfile = profile?.trim();
    final contextWindow = resolvedContextWindow(defaultContextWindows);
    return {
      'displayName': displayName.trim(),
      'agent': agent,
      'role': role,
      'useWorktree': useWorktree,
      if (launchArgs.isNotEmpty) 'args': launchArgs,
      if (chosenProfile != null && chosenProfile.isNotEmpty) 'profile': chosenProfile,
      'contextWindow': ?contextWindow,
      if (rolePrompt.trim().isNotEmpty) 'rolePrompt': rolePrompt.trim(),
    };
  }
}

class TeamTemplate {
  const TeamTemplate({required this.id, required this.label, required this.members});

  final String id;
  final String label;
  final List<TeamDraftMember> members;
}

/// 模板裡統筹的角色說明（三套模板共用）。
const teamLeaderRolePrompt = '负责拆分需求、分派任务并验收成员的结果。需要用户决定时，调用原生提问工具发起 2–4 个选项的提问卡（推荐项放第一个），确认后再动手。';

/// 角色說明最多幾個字（照 Unicode 字元算，同後端 `ROLE_PROMPT_MAX_CHARS`）。
const teamRolePromptMax = 4000;

/// 角色說明的第一行（成員列與新建面板收起時顯示）：去掉頭尾空白的第一個非空行；沒有內容時是 null。
String? rolePromptPreview(String? text) {
  for (final line in (text ?? '').split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  return null;
}

/// 角色說明的字數檢查：超過 [teamRolePromptMax] 時傳回提示（不送出），沒問題是 null。
String? rolePromptError(String text) =>
    text.trim().runes.length > teamRolePromptMax ? '角色说明最多 $teamRolePromptMax 字' : null;

/// 內建三套常用團隊編制模板，套用後可自由增刪與修改成員。
const teamTemplates = <TeamTemplate>[
  TeamTemplate(
    id: 'parallel3',
    label: '全栈并行三人组',
    members: [
      TeamDraftMember(
        displayName: '统筹',
        agent: 'claude',
        role: 'leader',
        useWorktree: false,
        rolePrompt: teamLeaderRolePrompt,
      ),
      TeamDraftMember(
        displayName: '前端主力',
        agent: 'agy',
        useWorktree: true,
        rolePrompt: '负责前端界面与交互的实现。完成后说明改动的文件与测试结果。',
      ),
      TeamDraftMember(
        displayName: '后端主力',
        agent: 'codex',
        useWorktree: true,
        rolePrompt: '负责后端接口、数据与服务的实现。完成后说明改动的文件与测试结果。',
      ),
    ],
  ),
  TeamTemplate(
    id: 'review2',
    label: '开发与审查二人组',
    members: [
      TeamDraftMember(
        displayName: '统筹',
        agent: 'claude',
        role: 'leader',
        useWorktree: false,
        rolePrompt: teamLeaderRolePrompt,
      ),
      TeamDraftMember(
        displayName: '独立审查员',
        agent: 'codex',
        useWorktree: false,
        rolePrompt: '负责审查代码与测试，指出问题与风险，不直接修改代码。',
      ),
    ],
  ),
  TeamTemplate(
    id: 'research3',
    label: '多视角调研组',
    members: [
      TeamDraftMember(
        displayName: '统筹',
        agent: 'claude',
        role: 'leader',
        useWorktree: false,
        rolePrompt: teamLeaderRolePrompt,
      ),
      TeamDraftMember(
        displayName: '代码调研员',
        agent: 'claude',
        useWorktree: false,
        rolePrompt: '负责阅读现有代码，整理相关模块、调用关系与问题所在。',
      ),
      TeamDraftMember(displayName: '方案评审员', agent: 'agy', useWorktree: false, rolePrompt: '负责评审实施方案，比较可选做法的利弊并给出建议。'),
    ],
  ),
];

/// 團隊動態時間線的篩選模式。
enum TeamFeedFilterKind { all, action, summary, member }

class TeamFeedFilter {
  const TeamFeedFilter._(this.kind, [this.sessionId]);

  static const all = TeamFeedFilter._(TeamFeedFilterKind.all);
  static const action = TeamFeedFilter._(TeamFeedFilterKind.action);
  static const summary = TeamFeedFilter._(TeamFeedFilterKind.summary);
  factory TeamFeedFilter.member(String sessionId) => TeamFeedFilter._(TeamFeedFilterKind.member, sessionId);

  final TeamFeedFilterKind kind;
  final String? sessionId;

  @override
  bool operator ==(Object other) => other is TeamFeedFilter && other.kind == kind && other.sessionId == sessionId;

  @override
  int get hashCode => Object.hash(kind, sessionId);
}

/// 依篩選條件過濾團隊時間線事件。[tasks] 是任務 ID → 任務：「待处理」照任務此刻的狀態決定列不列（見 [teamActionCards]）。
List<TeamEvent> filterTeamEvents(
  List<TeamEvent> events,
  TeamFeedFilter filter,
  TeamSummary summary, {
  Map<String, TeamTask> tasks = const {},
  bool watchdogEnabled = false,
}) {
  final visible = [
    for (final event in events)
      if (!event.isDirectVerification) event,
  ];
  return switch (filter.kind) {
    TeamFeedFilterKind.all => visible,
    TeamFeedFilterKind.action => () {
      final cards = teamActionCards(visible, tasks, watchdogEnabled: watchdogEnabled);
      return [
        for (final event in visible)
          if (cards.contains(event.seq) ||
              // 成員等你批准或已暫停時，它名下的動態照舊列出；恢復卡、暫停卡、看守卡與審批卡只照上面的規則，已取消、
              // 已完成的任務的卡片也不列。
              (event.kind != 'approval' &&
                  event.kind != 'recovery' &&
                  event.kind != 'task_blocked' &&
                  event.kind != 'team_watchdog' &&
                  !event.isLeaderNotice &&
                  event.sessionId != null &&
                  !const {'cancelled', 'done'}.contains(tasks[event.taskId]?.status) &&
                  (summary.memberBySession(event.sessionId!)?.needsAttention ?? false)))
            event,
      ];
    }(),
    TeamFeedFilterKind.summary => [
      for (final event in visible)
        if (event.kind == 'user_msg' ||
            event.kind == 'leader_plan' ||
            event.kind == 'dispatch' ||
            event.kind == 'task_done' ||
            event.kind == 'task_blocked' ||
            event.kind == 'task_cancelled' ||
            (watchdogEnabled && event.kind == 'team_watchdog') ||
            (event.kind == 'verify' && !event.verifyJob.active) ||
            event.kind == 'approval' ||
            event.kind == 'recovery')
          event,
    ],
    TeamFeedFilterKind.member => [
      for (final event in visible)
        if (event.sessionId == filter.sessionId ||
            (event.kind == 'user_msg' && event.payload['targetSessionId'] == filter.sessionId))
          event,
    ],
  };
}

/// 成員卡片裡的一段文字：一則回覆，或找不到對應回覆的結論卡。[conclusion] 是跟這則回覆同一段文字的結論卡（帶著
/// 改動檔案數），不另外顯示，供團隊會話頁的成員卡片使用。
typedef TeamBubbleEntry = ({TeamEvent event, TeamEvent? conclusion});

/// 專案根目錄 `tap-code.json` 裡的一項驗證（後端第 19 節的驗證佇列）。
class TeamVerifyDefinition {
  const TeamVerifyDefinition({required this.name, required this.command, required this.group});

  factory TeamVerifyDefinition.fromJson(Map<String, dynamic> json) => TeamVerifyDefinition(
    name: _as<String>(json['name']) ?? '',
    command: _as<String>(json['command']) ?? '',
    group: _as<String>(json['group']) ?? '',
  );

  final String name;
  final String command;

  /// 資源組：同一組同時跑的數目有上限，排隊照它算。
  final String group;
}

/// 一個驗證工作（`GET /teams/{id}/verify` 的 `jobs`，時間線 `verify` 事件的 payload 也是這個格式）。
class TeamVerifyJob {
  const TeamVerifyJob({
    required this.jobId,
    required this.name,
    required this.status,
    this.group = '',
    this.commit = '',
    this.contentHash = '',
    this.sourceDir = '',
    this.branch = '',
    this.requesters = const [],
    this.queuedAt = 0,
    this.requestedAt,
    this.requests = const {},
    this.startedAt,
    this.finishedAt,
    this.exitCode,
    this.durationMs = 0,
    this.tail = '',
  });

  factory TeamVerifyJob.fromJson(Map<String, dynamic> json) => TeamVerifyJob(
    jobId: _as<String>(json['jobId']) ?? _as<String>(json['id']) ?? '',
    name: _as<String>(json['name']) ?? '',
    status: _as<String>(json['status']) ?? 'queued',
    group: _as<String>(json['group']) ?? '',
    commit: _as<String>(json['commit']) ?? '',
    contentHash: _as<String>(json['contentHash']) ?? '',
    sourceDir: _as<String>(json['sourceDir']) ?? '',
    branch: _as<String>(json['branch']) ?? '',
    requesters: [
      for (final item in json['requesters'] as List? ?? const [])
        if (item is String) item,
    ],
    queuedAt: _int(json['queuedAt']),
    requestedAt: json['requestedAt'] is num ? (json['requestedAt'] as num).toInt() : null,
    requests: {
      if (json['requests'] case final Map map)
        for (final MapEntry(:key, :value) in map.entries)
          if (key is String && value is num) key: value.toInt(),
    },
    startedAt: json['startedAt'] is num ? (json['startedAt'] as num).toInt() : null,
    finishedAt: json['finishedAt'] is num ? (json['finishedAt'] as num).toInt() : null,
    exitCode: json['exitCode'] is num ? (json['exitCode'] as num).toInt() : null,
    durationMs: _int(json['durationMs']),
    tail: _as<String>(json['tail']) ?? '',
  );

  final String jobId;
  final String name;

  /// `queued`、`running`、`passed`、`failed`、`interrupted`。
  final String status;
  final String group;
  final String commit;

  /// 快照內容的雜湊（後端的 tree）：相同內容沿用既有工作時照它比對，提交不同（只改了提交訊息）也算同一份。舊的後端沒有。
  final String contentHash;
  final String sourceDir;
  final String branch;

  /// 要求驗證的成員會話（從頁面要求的沒有）。
  final List<String> requesters;
  final int queuedAt;

  /// 最近一次被要求的時刻（新建、加入排隊中的工作、沿用結果都會更新）；舊的後端沒有。
  final int? requestedAt;

  /// 每位要求者最近一次要求的時刻（會話 ID → 毫秒；從頁面要求的記在 `page`）；舊的後端沒有，是空的。
  final Map<String, int> requests;
  final int? startedAt;
  final int? finishedAt;
  final int? exitCode;

  /// 用時（毫秒；執行中是到後端回應那一刻為止）。
  final int durationMs;

  /// 日誌最後幾行（後端存的摘要）。
  final String tail;

  bool get active => status == 'queued' || status == 'running';
  bool get failed => status == 'failed';
}

/// `GET /teams/{id}/verify`：驗證項目與最近的工作（排隊、執行中、最近 50 個結果）。
class TeamVerifyReport {
  const TeamVerifyReport({required this.definitions, required this.jobs});

  factory TeamVerifyReport.fromJson(Map<String, dynamic> json) => TeamVerifyReport(
    definitions: [
      for (final item in json['verify'] as List? ?? const [])
        if (item is Map) TeamVerifyDefinition.fromJson(item.cast<String, dynamic>()),
    ],
    jobs: [
      for (final item in json['jobs'] as List? ?? const [])
        if (item is Map) TeamVerifyJob.fromJson(item.cast<String, dynamic>()),
    ],
  );

  final List<TeamVerifyDefinition> definitions;
  final List<TeamVerifyJob> jobs;

  /// 驗證分頁的三組：執行中、排隊中（照排隊的先後）、最近的結果（新的在前）。
  ({List<TeamVerifyJob> running, List<TeamVerifyJob> queued, List<TeamVerifyJob> recent}) get groups => (
    running: [
      for (final job in jobs)
        if (job.status == 'running') job,
    ],
    queued: [
      for (final job in jobs)
        if (job.status == 'queued') job,
    ]..sort((a, b) => a.queuedAt.compareTo(b.queuedAt)),
    recent: [
      for (final job in jobs)
        if (!job.active) job,
    ]..sort((a, b) => (b.finishedAt ?? 0).compareTo(a.finishedAt ?? 0)),
  );

  /// 排隊中的工作在同一個資源組裡排第幾位（從 1 算起；不在排隊時是 null）。
  int? queuePosition(TeamVerifyJob job) {
    if (job.status != 'queued') return null;
    final same = [
      for (final other in jobs)
        if (other.status == 'queued' && other.group == job.group) other,
    ]..sort((a, b) => a.queuedAt.compareTo(b.queuedAt));
    final at = same.indexWhere((other) => other.jobId == job.jobId);
    return at < 0 ? null : at + 1;
  }
}

/// 驗證狀態的文字。
String verifyStatusLabel(String status) => switch (status) {
  'queued' => '排队中',
  'running' => '正在执行',
  'passed' => '通过',
  'failed' => '失败',
  'interrupted' => '已中断',
  _ => status,
};

/// 驗證的用時：「8 秒」「3 分 5 秒」「1 小时 2 分」。
String verifyDurationText(int ms) {
  final seconds = (ms / 1000).round();
  if (seconds < 60) return '$seconds 秒';
  final minutes = seconds ~/ 60;
  if (minutes < 60) return seconds % 60 == 0 ? '$minutes 分' : '$minutes 分 ${seconds % 60} 秒';
  return minutes % 60 == 0 ? '${minutes ~/ 60} 小时' : '${minutes ~/ 60} 小时 ${minutes % 60} 分';
}

/// 驗證結束（或開始）的時間：今天的寫「12:34」，不是今天的寫「12月3日 12:34」（照裝置時區）。[now] 給測試固定今天。
String verifyTimeText(int ms, {DateTime? now}) {
  final at = DateTime.fromMillisecondsSinceEpoch(ms);
  final today = now ?? clock.now();
  String two(int value) => value.toString().padLeft(2, '0');
  final time = '${two(at.hour)}:${two(at.minute)}';
  final sameDay = at.year == today.year && at.month == today.month && at.day == today.day;
  return sameDay ? time : '${at.month}月${at.day}日 $time';
}

/// 要求驗證的是誰：成員名稱（照團隊摘要），從頁面要求、沒有要求者時寫「你」。
String verifyRequestersText(TeamVerifyJob job, TeamSummary summary) {
  final names = [for (final id in job.requesters) summary.memberBySession(id)?.displayName ?? '已移出的成员'];
  return names.isEmpty ? '你' : names.toSet().join('、');
}

/// 頁頂的驗證摘要：有執行中或排隊中的驗證時寫「验证 N 项进行中」，沒有時是 null。
String? verifySummaryText(TeamStats stats) {
  final count = stats.verifyRunning + stats.verifyQueued;
  return count > 0 ? '验证 $count 项进行中' : null;
}

/// 時間線上的驗證事件照工作合併：同一個 `jobId` 只留最新的一則（排隊、開始、結束各寫一則，頁面只顯示最新狀態）。
List<TeamEvent> latestVerifyOnly(List<TeamEvent> events) {
  final latest = <String, int>{};
  var hasDirect = false;
  for (final event in events) {
    if (event.isDirectVerification) {
      hasDirect = true;
      continue;
    }
    if (event.kind != 'verify') continue;
    final id = event.verifyJob.jobId;
    if (id.isEmpty) continue;
    if ((latest[id] ?? -1) < event.seq) latest[id] = event.seq;
  }
  if (latest.isEmpty && !hasDirect) return events;
  return [
    for (final event in events)
      if (!event.isDirectVerification &&
          (event.kind != 'verify' || event.verifyJob.jobId.isEmpty || latest[event.verifyJob.jobId] == event.seq))
        event,
  ];
}

/// 從輸入游標前的文字偵測是否正在輸入 `@成员`；回傳查詢關鍵字（null 表示未觸發）。
String? activeMentionQuery(String text, int cursor) {
  final safeCursor = cursor.clamp(0, text.length);
  final before = text.substring(0, safeCursor);
  final match = RegExp(r'(?:^|\s)@([^\s@]*)$').firstMatch(before);
  return match?.group(1);
}

/// 依輸入關鍵字篩選可 `@` 提及的團隊成員（一律排除已封存的卸任代理席位）。
List<TeamMember> matchMentionMembers(List<TeamMember> members, String query) {
  final eligible = [
    for (final member in members)
      if (!member.leadershipSeatArchived) member,
  ];
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return eligible;
  return [
    for (final member in eligible)
      if (member.displayName.toLowerCase().contains(needle)) member,
  ];
}

final _mentionBoundary = RegExp(r'^[\s，：,:]');

/// 解析訊息中的 `@成员名称` 及其位置（對應 server/src/teams.rs 的 `parse_mention`）：優先比對顯示名稱最長的成員，
/// 避免名稱前綴互相干擾；名稱後須為結尾、空白或中英文逗號／冒號；排除已封存的卸任代理席位。
({TeamMember member, int index, int length})? parseTeamMentionMatch(String text, List<TeamMember> members) {
  if (text.isEmpty || members.isEmpty) return null;
  final sorted = [
    for (final member in members)
      if (!member.leadershipSeatArchived) member,
  ]..sort((a, b) => b.displayName.runes.length.compareTo(a.displayName.runes.length));
  for (final member in sorted) {
    if (member.displayName.isEmpty) continue;
    final needle = '@${member.displayName}';
    final pos = text.indexOf(needle);
    if (pos < 0) continue;
    final after = text.substring(pos + needle.length);
    if (after.isEmpty || _mentionBoundary.hasMatch(after)) {
      return (member: member, index: pos, length: needle.length);
    }
  }
  return null;
}

/// 解析訊息中的 `@成员名称`（對應 server/src/teams.rs 的 `parse_mention`）：優先比對顯示名稱最長的成員，
/// 避免名稱前綴互相干擾；名稱後須為結尾、空白或中英文逗號／冒號；排除已封存的卸任代理席位。
TeamMember? parseTeamMention(String text, List<TeamMember> members) => parseTeamMentionMatch(text, members)?.member;

/// 是否為「句中提及」而非開頭指定收件人的 `@成员`（開頭前有非空白正文且被提及者不是統籌席位）。
TeamMember? midSentenceTeamMention(String text, List<TeamMember> members) {
  final match = parseTeamMentionMatch(text, members);
  if (match == null || match.member.isLeadershipSeat) return null;
  final before = text.substring(0, match.index).trim();
  return before.isEmpty ? null : match.member;
}

/// 去掉草稿開頭既有的 `@成员` 前綴（含其後空白與常見分隔符），若開頭不是成員提及則原樣回傳。
String stripLeadingTeamMention(String text, List<TeamMember> members) {
  final trimmed = text.trimLeft();
  if (!trimmed.startsWith('@') || members.isEmpty) return trimmed;
  final sorted = [
    for (final member in members)
      if (!member.leadershipSeatArchived && member.displayName.isNotEmpty) member,
  ]..sort((a, b) => b.displayName.runes.length.compareTo(a.displayName.runes.length));
  for (final member in sorted) {
    final needle = '@${member.displayName}';
    if (!trimmed.startsWith(needle)) continue;
    final rest = trimmed.substring(needle.length);
    if (rest.isEmpty) return '';
    if (_mentionBoundary.hasMatch(rest)) {
      return rest.replaceFirst(RegExp(r'^[\s，：,:]+'), '');
    }
  }
  return trimmed;
}

/// 將草稿開頭的 `@成员` 替換為 [member]（若原先已有其他 `@成员` 開頭則取代之，避免疊出 `@A @B`）。
String replaceLeadingTeamMention(String text, TeamMember member, List<TeamMember> members) {
  final body = stripLeadingTeamMention(text, members);
  final prefix = '@${member.displayName} ';
  return body.isEmpty ? prefix : '$prefix$body';
}

/// 決定這則團隊訊息的收件人（對應 server/src/teams.rs 的 `send_message`）：
/// 有合法 `@成员` 時發給該成員（`mentioned: true`），否則預設發給目前當值統籌（[effectiveLeaderSessionId] 優先，
/// 其次 `isEffectiveLeader`；若為新後端交接凍結無當值則不誤發給第一位普通成員）。
({TeamMember? target, bool mentioned}) resolveTeamTarget(
  String text,
  List<TeamMember> members, {
  String? effectiveLeaderSessionId,
  bool hasLeadershipFields = false,
}) {
  final mentioned = parseTeamMention(text, members);
  if (mentioned != null) return (target: mentioned, mentioned: true);
  if (effectiveLeaderSessionId != null && effectiveLeaderSessionId.isNotEmpty) {
    final byId = members.where((m) => m.sessionId == effectiveLeaderSessionId).firstOrNull;
    if (byId != null) return (target: byId, mentioned: false);
  }
  final effective = members.where((member) => member.hasEffectiveLeaderField && member.isEffectiveLeader).firstOrNull;
  if (effective != null) return (target: effective, mentioned: false);
  if (hasLeadershipFields || members.any((m) => m.hasEffectiveLeaderField)) {
    return (target: null, mentioned: false);
  }
  final leader = members.where((member) => member.isLeader).firstOrNull ?? members.firstOrNull;
  return (target: leader, mentioned: false);
}

/// 依完整 [TeamSummary] 決定這則團隊訊息的收件人。
({TeamMember? target, bool mentioned}) resolveTeamTargetForSummary(String text, TeamSummary summary) =>
    resolveTeamTarget(
      text,
      summary.members,
      effectiveLeaderSessionId: summary.effectiveLeaderSessionId,
      hasLeadershipFields: summary.hasLeadershipFields,
    );

/// 團隊輸入框空白時的提示文字：短到手機單行放得下、不寫 CLI 名稱（避免 Safari 誤認成驗證碼欄位）。
String teamComposerPlaceholder(TeamMember? target, {required bool mentioned, TeamSummary? summary}) {
  if (mentioned && target != null && target.displayName.isNotEmpty) return '发给 ${target.displayName}…';
  if (summary?.leaderVacation?.isTransitioning == true && target == null) return '正在交接，可 @成员 直接沟通…';
  if (target != null && !target.isLeadershipSeat && target.displayName.isNotEmpty) return '发给 ${target.displayName}…';
  if (target != null && target.isDeputyLeader) return '发给临时统筹…';
  return '发给统筹…';
}

/// 團隊輸入卡左下角不佔額外高度的收件人標示文字。
String teamTargetBadgeText(TeamMember target, {required bool mentioned}) {
  if (!mentioned && target.isDeputyLeader) return '发给临时统筹';
  if (!mentioned && target.isLeadershipSeat) return '发给统筹';
  return '发给 ${target.displayName}';
}

/// 空閒自動休眠可選分鐘數（0 表示關閉自動休眠）。
const teamIdleSleepPresets = <({int minutes, String label})>[
  (minutes: 0, label: '关闭'),
  (minutes: 5, label: '5 分钟'),
  (minutes: 10, label: '10 分钟'),
  (minutes: 30, label: '30 分钟'),
];

/// 成員即時狀態對應的使用者可見簡體中文標籤。[cli] 是成員會話這一刻的 CLI 狀態：工作中而 CLI 正在重新連線模型服務時寫
/// 「正在重新连接（第 2/5 次）」。
String memberStateLabel(TeamMember member, {CliState? cli}) {
  if (member.isOnVacation || member.liveState == 'vacation') return '休假中';
  return switch (member.liveState) {
    'standby' => '待启动',
    'waiting_approval' => '等你批准',
    'running' => retryText(cli) ?? (member.isLeadershipSeat ? '统筹中' : '工作中'),
    'blocked' => '已暂停',
    'done' => '已完成',
    'sleeping' => member.isLeadershipSeat ? '待命' : '休眠中',
    'ended' => '已结束',
    'quota_exhausted' => quotaExhaustedText(member.quota),
    _ => '待命',
  };
}

/// 額度用完的狀態文字：「额度已用完 · 12:34 重置」（照這台裝置的時區）；不是今天重置的寫日期，沒有重置時間時只寫
/// 「额度已用完」。[now] 給測試固定今天是哪一天。
String quotaExhaustedText(TeamMemberQuota? quota, {DateTime? now}) {
  final at = quota?.resetsAt;
  if (at == null || at <= 0) return '额度已用完';
  final reset = DateTime.fromMillisecondsSinceEpoch(at);
  final today = now ?? clock.now();
  String two(int value) => value.toString().padLeft(2, '0');
  final time = '${two(reset.hour)}:${two(reset.minute)}';
  final sameDay = reset.year == today.year && reset.month == today.month && reset.day == today.day;
  return sameDay ? '额度已用完 · $time 重置' : '额度已用完 · ${reset.month}月${reset.day}日 $time 重置';
}

/// 團隊在側欄的一行狀態摘要：活躍人數照 [teamActiveCount]（與團隊頁的「3/6」同一個口徑，工作中或等你回應）。
String teamSummaryText(TeamSummary team, {bool watchdogEnabled = false}) {
  final st = team.stats;
  final roster = team.activeMembers;
  final active = '${teamActiveCount(team)}/${roster.length} 活跃';
  if (st.blockedTasks > 0) return '${st.blockedTasks} 项受阻 · $active';
  if (st.waitingApprovals > 0) return '${st.waitingApprovals} 项待批 · $active';
  if (watchdogEnabled && st.attentionTasks > 0) return '${st.attentionTasks} 项异常 · $active';
  if (watchdogEnabled && team.watchdog?.isLeaderUnavailable == true) {
    final label = switch (team.watchdog?.leaderBlockReason) {
      'missing' => '尚未设置统筹',
      'queueFailed' => '统筹队列受阻',
      _ => '统筹未运行',
    };
    return '$label · $active';
  }
  if (st.allDone) return '全部完成 · ${st.totalTasks} 项任务';
  if (st.totalTasks > 0) return '$active · 任务 ${st.doneTasks}/${st.totalTasks}';
  if (teamActiveCount(team) > 0) return '${roster.length} 名成员 · $active';
  if (roster.isNotEmpty && roster.every((m) => m.isStandby)) {
    return '${roster.length} 名成员 · 待启动';
  }
  final sleeping = roster.where((m) => m.isSleeping).length;
  if (sleeping > 0) {
    return '${roster.length} 名成员 · $sleeping 休眠中';
  }
  return '${roster.length} 名成员 · 待命';
}

/// 支援需求流程圖時的側欄團隊卡片第二行中性摘要（不再重複標示琥珀待批或受阻字樣，待處理統一由側欄頂部篩選、頁籤角標與需求軌呈現）。
String teamNeutralSummaryText(TeamSummary team, {int? openRequirements}) {
  final st = team.stats;
  final roster = team.activeMembers;
  final active = '${teamActiveCount(team)}/${roster.length} 活跃';
  if (openRequirements != null && openRequirements > 0) {
    return '$openRequirements 项需求进行中 · $active';
  }
  if (st.allDone) return '全部完成 · ${st.totalTasks} 项任务';
  if (st.totalTasks > 0) return '$active · 任务 ${st.doneTasks}/${st.totalTasks}';
  if (teamActiveCount(team) > 0) return '${roster.length} 名成员 · $active';
  if (roster.isNotEmpty && roster.every((m) => m.isStandby)) {
    return '${roster.length} 名成员 · 待启动';
  }
  final sleeping = roster.where((m) => m.isSleeping).length;
  if (sleeping > 0) {
    return '${roster.length} 名成员 · $sleeping 休眠中';
  }
  return '${roster.length} 名成员 · 待命';
}

/// 從後端非 2xx JSON `{ code, error }` 提取結構化錯誤碼（無或非 Map 時為 null）。
String? apiErrorCode(Object error) {
  if (error is ApiError && error.body is Map) {
    final code = (error.body as Map)['code'];
    if (code is String && code.isNotEmpty) return code;
  }
  return null;
}

/// 轉派任務可以選的成員（恢復列的「转派给其他成员」在按鈕旁列出，由使用者選擇，避免自動挑到
/// 等你批准、已結束或待启动的成員）：統籌與這個任務現在的負責人以外的成員，照團隊的順序。待启动、休眠中、已結束的成員
/// 照樣列出，後端轉派時先喚醒他（`ensure_member_running`），選單上照 [memberStateLabel] 標出現在的狀態。
List<TeamMember> reassignTargets(TeamSummary summary, TeamTask? task, {String? fallbackAssignee}) {
  final current = task?.assigneeSessionId ?? fallbackAssignee;
  return [
    for (final member in summary.regularMembers)
      if (member.sessionId != current) member,
  ];
}

/// 團隊頁操作失敗時給使用者看的原因：後端回的錯誤照它的訊息；其他的（Dart 的例外，原文是給開發者看的）寫成
/// 「<動作>失败，请稍后重试」，不把例外原文印在畫面上。
String teamFailure(Object error, String action) => switch (error) {
  ApiError(:final message) when message.isNotEmpty => message,
  _ => '$action失败，请稍后重试',
};

/// 從成員的啟動參數（`members[].args`）解析出來的模型、思考強度、審批模式與快速模式。
typedef TeamMemberLaunch = ({String? model, String? effort, String? mode, bool fast});

String? _stripQuotes(String raw) {
  final trimmed = raw.trim();
  if (trimmed.length >= 2 &&
      ((trimmed.startsWith('"') && trimmed.endsWith('"')) || (trimmed.startsWith("'") && trimmed.endsWith("'")))) {
    return trimmed.substring(1, trimmed.length - 1);
  }
  return trimmed.isEmpty ? null : trimmed;
}

/// 解析成員啟動參數 `args` 中由 [startArgs] 產生的設定（供尚未啟動或尚無 `cliStatus` 的成員顯示模型與詳情）。
TeamMemberLaunch parseMemberLaunchArgs(String agent, List<String> args) {
  String? model;
  String? effort;
  String? mode;
  var fast = false;
  String? sandbox;
  String? approval;

  String? valueAt(int i, String arg) {
    final eq = arg.indexOf('=');
    if (eq >= 0) return arg.substring(eq + 1);
    return i + 1 < args.length ? args[i + 1] : null;
  }

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    final eq = arg.indexOf('=');
    final inline = arg.startsWith('--') && eq >= 0;
    final flag = inline ? arg.substring(0, eq) : arg;

    if (flag == '--model' || flag == '-m') {
      final value = valueAt(i, arg);
      if (!inline && i + 1 < args.length) i++;
      if (value != null && value.isNotEmpty) model = value;
      continue;
    }
    if (flag == '--effort') {
      final value = valueAt(i, arg);
      if (!inline && i + 1 < args.length) i++;
      if (value != null && value.isNotEmpty) effort = value;
      continue;
    }
    if (flag == '--permission-mode') {
      final value = valueAt(i, arg);
      if (!inline && i + 1 < args.length) i++;
      if (value != null && value.isNotEmpty) mode = value == 'default' ? 'manual' : value;
      continue;
    }
    if (flag == '--mode') {
      final value = valueAt(i, arg);
      if (!inline && i + 1 < args.length) i++;
      mode = (value == null || value.isEmpty) ? 'manual' : value;
      continue;
    }
    if (flag == '--fast-mode') {
      final value = valueAt(i, arg);
      if (!inline && i + 1 < args.length) i++;
      fast = value == 'on' || value == 'true';
      continue;
    }
    if (flag == '--approve-for-me') {
      mode = 'auto-review';
      continue;
    }
    if (flag == '--sandbox') {
      final value = valueAt(i, arg);
      if (!inline && i + 1 < args.length) i++;
      sandbox = value;
      continue;
    }
    if (flag == '--ask-for-approval') {
      final value = valueAt(i, arg);
      if (!inline && i + 1 < args.length) i++;
      approval = value;
      continue;
    }
    if (flag == '-c' || flag == '--config') {
      final value = valueAt(i, arg);
      if (!inline && i + 1 < args.length) i++;
      if (value == null) continue;
      final kv = value.indexOf('=');
      if (kv <= 0) continue;
      final key = value.substring(0, kv).trim();
      final val = _stripQuotes(value.substring(kv + 1));
      if (key == 'model_reasoning_effort' && val != null) effort = val;
      if (key == 'service_tier' && val != null) fast = val == 'fast';
      continue;
    }
  }

  if (mode == null && agent == 'codex' && (sandbox != null || approval != null)) {
    if (sandbox == 'danger-full-access' && approval == 'never') {
      mode = 'full-access';
    } else if (sandbox == 'read-only') {
      mode = 'read-only';
    } else if (sandbox == 'workspace-write') {
      mode = 'auto';
    }
  }

  return (model: model, effort: effort, mode: mode, fast: fast);
}

String? _formatMemberModel(String agent, CliStatus? status, String? launchModel) {
  if (status != null && ((status.model ?? '').isNotEmpty || (status.modelName ?? '').isNotEmpty)) {
    final text = modelLabel(status);
    if (text.isNotEmpty) return text;
  }
  if (launchModel == null || launchModel.isEmpty || launchModel == 'default') return null;
  final listed = cliOf(agent)?.options?.models(null) ?? const [];
  final match = listed.where((item) => item.value == launchModel).firstOrNull;
  return match?.label ?? launchModel;
}

String? _formatMemberEffort(String? effort) {
  if (effort == null || effort.isEmpty || effort == 'auto') return null;
  final label = effortLabels[effort];
  return label != null && label.isNotEmpty ? label : effort;
}

String? _formatMemberMode(String agent, String? rawMode, {required bool fromStatus}) {
  if (rawMode == null || rawMode.isEmpty) return null;
  if (!fromStatus && rawMode == 'default') return null;
  final cli = cliOf(agent);
  if (cli != null) {
    if (fromStatus) return cli.modeLabel(rawMode);
    if (agent == 'claude') return claudeModeName(rawMode);
    if (agent == 'codex') return codexModeName(rawMode);
    return cli.options?.modeName(rawMode) ?? cli.modeLabel(rawMode);
  }
  return rawMode;
}

/// 團隊成員名稱旁顯示與詳情浮層所需的彙總指標。
class TeamMemberMetrics {
  const TeamMemberMetrics({
    this.context,
    required this.limits,
    required this.ring,
    this.model,
    this.effort,
    this.mode,
    this.fast = false,
    this.standby = false,
    this.poolQuota = false,
  });

  /// 上下文用量（尚未啟動的成員一律為 null，不畫上下文圈）。
  final ContextDetail? context;

  /// 與會話狀態列相同的額度時間窗；沒有原生讀數時才使用插件提供的帳號池額度。
  final List<Limit> limits;

  /// 額度圈各段。
  final StatusRing ring;

  /// 模型顯示名稱（已啟動優先取 `cliStatus`，否則從 `args` 反推）。
  final String? model;

  /// 思考強度顯示名稱。
  final String? effort;

  /// 審批模式顯示名稱。
  final String? mode;

  /// 是否啟用快速模式。
  final bool fast;

  /// 成員是否尚未啟動。
  final bool standby;
  final bool poolQuota;

  /// 上下文達八成以上。
  bool get contextHigh => (context?.percent ?? 0) >= 80;

  /// 任一額度窗口達八成以上。
  bool get quotaHigh => ring.arcs.any((limit) => limit.usedPercent >= 80);

  /// 是否有可畫出的額度圈。
  bool get hasQuotaRing => ring.week != null || ring.model != null || ring.short != null;

  /// 成員名稱旁是否有任何圖示或模型標記可顯示。
  bool get hasInlineBadge => context != null || hasQuotaRing || (model != null && model!.isNotEmpty);

  /// 點開詳情浮層是否有任一項可顯示（上下文、模型、強度、審批模式、額度）。
  bool get hasDetail =>
      context != null ||
      limits.isNotEmpty ||
      (model != null && model!.isNotEmpty) ||
      (effort != null && effort!.isNotEmpty) ||
      (mode != null && mode!.isNotEmpty);
}

/// 彙總單一團隊成員的上下文、額度與模型設定（供名稱旁小圖示與點擊／滑過詳情共用）。
TeamMemberMetrics resolveMemberMetrics(
  TeamMember member, {
  List<Pace> quota = const [],
  List<Limit> extraLimits = const [],
  int? now,
  AgyAutoStatus? agyAutoStatus,
  bool awaitAgyAutoCheck = false,
}) {
  final status = member.cliStatus;
  final launch = parseMemberLaunchArgs(member.agent, member.args);
  final standby = member.isStandby;

  // 尚未啟動的成員不畫上下文圈。
  final context = standby ? null : contextDetailFor(status: status, sessionContextWindow: member.contextWindow);

  // cliStatus 已由後端合併一小時內的 statusLine，不需再讀會話或查詢 CLI。
  final limits = sessionQuotaLimits(
    agent: member.agent,
    windows: quota,
    status: status,
    extraLimits: extraLimits,
    now: now,
  );
  final ring = statusRing(limits, status?.model ?? launch.model);

  // 模型與強度以 CLI 實際回報的為準：CLI 回報了模型就不再拿啟動參數的強度補（啟動參數可能被 CLI 拒絕，例如 agy 的
  // 「--model 含強度的標籤 --effort high」，實際跑的是別的模型）。
  final model = _formatMemberModel(member.agent, status, launch.model);
  // 只限 agy（強度寫在標籤裡）：其他 CLI 的狀態只回報模型時照舊用啟動參數的強度。
  final reported = member.agent == 'agy' && ((status?.model ?? '').isNotEmpty || (status?.modelName ?? '').isNotEmpty);
  final effort = _formatMemberEffort(status?.effort ?? (reported ? null : launch.effort));
  final fromStatus = (status?.permissionMode ?? '').isNotEmpty;
  // Antigravity 的 --mode auto 只是啟動意圖，實際可用性取決於沙箱與帳號；未收到狀態列前不照啟動參數顯示 Auto，
  // 收到 auto 回報時亦照後端可用性判定（衝突或尚未確認前不顯示 Auto mode）。
  final fallbackMode = member.agent == 'agy' && launch.mode == 'auto' ? null : launch.mode;
  final rawMode = fromStatus ? status!.permissionMode : fallbackMode;
  final effectiveMode = member.agent == 'agy'
      ? agyDisplayMode(reportedMode: rawMode, autoStatus: agyAutoStatus, awaitBackendCheck: awaitAgyAutoCheck)
      : rawMode;
  final mode = _formatMemberMode(member.agent, effectiveMode, fromStatus: fromStatus);
  final fast = status?.speed == 'fast' || (status?.speed == null && launch.fast);

  return TeamMemberMetrics(
    context: context,
    limits: limits,
    ring: ring,
    model: model,
    effort: effort,
    mode: mode,
    fast: fast,
    standby: standby,
    poolQuota: extraLimits.isNotEmpty && identical(limits, extraLimits),
  );
}

final _mdFenceLine = RegExp(r'^\s*(?:`{3,}|~{3,})');
final _mdRuleLine = RegExp(r'^\s*(?:[-*_]\s*){3,}$');
final _mdTableSep = RegExp(r'^\s*\|?(?:\s*:?-{2,}:?\s*\|)+\s*:?-{2,}:?\s*\|?\s*$');
final _mdLinePrefix = RegExp(r'^\s*(?:>+\s*|#{1,6}\s+|(?:[-*+]\s+(?:\[[ xX]\]\s+)?|\d+\.\s+))+');
final _mdImage = RegExp(r'!\[([^\]]*)\]\([^)]*\)');
final _mdLink = RegExp(r'\[([^\]]+)\]\([^)]*\)');
final _mdInlineCode = RegExp(r'`+([^`]+)`+');
final _mdBoldItalic = RegExp(r'(?<!\\)\*\*\*([^*]+?)(?<!\\)\*\*\*');
final _mdBold = RegExp(r'(?<!\\)\*\*([^*]+?)(?<!\\)\*\*|(?<![\w\\])__([^_]+?)(?<!\\)__(?!\w)');
final _mdItalic = RegExp(r'(?<!\\)\*([^*]+?)(?<!\\)\*|(?<![\w\\])_([^_]+?)(?<!\\)_(?!\w)');
final _mdStrike = RegExp(r'~~([^~]+)~~');
final _mdEscape = RegExp(r'\\([\\`*_{}\[\]()#+\-.!~|])');
final _mdSpaces = RegExp(r'\s+');

/// 去掉單行文字中的常見 Markdown 標記並壓縮多餘空白，保留可讀正文。
String stripMarkdownInline(String line) {
  var text = line.trim();
  if (text.isEmpty) return '';
  text = text.replaceFirst(_mdLinePrefix, '');
  // 表格列去掉外圍與儲存格分隔線。
  if (text.startsWith('|') && text.endsWith('|') && text.length > 1) {
    text = text.substring(1, text.length - 1).replaceAll('|', ' ');
  }
  text = text.replaceAllMapped(_mdImage, (m) => m.group(1) ?? '');
  text = text.replaceAllMapped(_mdLink, (m) => m.group(1) ?? '');
  text = text.replaceAllMapped(_mdInlineCode, (m) => m.group(1) ?? '');
  text = text.replaceAllMapped(_mdBoldItalic, (m) => m.group(1) ?? '');
  text = text.replaceAllMapped(_mdBold, (m) => m.group(1) ?? m.group(2) ?? '');
  text = text.replaceAllMapped(_mdItalic, (m) => m.group(1) ?? m.group(2) ?? '');
  text = text.replaceAllMapped(_mdStrike, (m) => m.group(1) ?? '');
  text = text.replaceAllMapped(_mdEscape, (m) => m.group(1) ?? '');
  return text.replaceAll(_mdSpaces, ' ').trim();
}

/// 取成員這一輪最新回覆的第一行純文字摘要：跳過空行、程式碼圍欄、水平線與表格分隔線，並去掉 Markdown 標記。
String progressPreviewLine(String raw) {
  if (raw.trim().isEmpty) return '';
  for (final line in raw.split(RegExp(r'\r?\n'))) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    if (_mdFenceLine.hasMatch(trimmed) || _mdRuleLine.hasMatch(trimmed) || _mdTableSep.hasMatch(trimmed)) continue;
    final clean = stripMarkdownInline(trimmed);
    if (clean.isNotEmpty) return clean;
  }
  return '';
}

/// 成員進度的相對時間寫法（「刚刚」「1 分钟前」「2 小时前」「3 天前」，一週以上寫月-日）。
String progressRelativeTime(int at, int now) {
  if (at <= 0) return '';
  final diffMs = now - at;
  final seconds = diffMs <= 0 ? 0 : (diffMs / 1000).round();
  if (seconds < 60) return '刚刚';
  final minutes = seconds ~/ 60;
  if (minutes < 60) return '$minutes 分钟前';
  final hours = minutes ~/ 60;
  if (hours < 24) return '$hours 小时前';
  final days = hours ~/ 24;
  if (days < 7) return '$days 天前';
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  return '${date.month}-${date.day}';
}

/// 單一成員目前應顯示的進度資訊：僅在成員工作中（`running`、`waiting_approval`）且有非空進度內容時回傳，
/// 空閒、休眠、待啟動、已完成、已暫停、已結束時一律回傳 null。
({String summary, String fullText, String timeText})? visibleMemberProgress(TeamMember member, {int? now}) {
  if (!member.isWorking) return null;
  final progress = member.progress;
  if (progress == null) return null;
  final summary = progressPreviewLine(progress.text);
  if (summary.isEmpty) return null;
  final clock = now ?? DateTime.now().millisecondsSinceEpoch;
  return (summary: summary, fullText: progress.text, timeText: progressRelativeTime(progress.at, clock));
}

final _reviewTitlePattern = RegExp(r'^统筹评价了「(.+?)」：');

/// 未決評價請求的最長有效時間（2 小時）：超過此視窗仍無對應評價的舊請求自動收尾，避免永久顯示等待中。
const int pendingReviewMaxAgeMs = 2 * 60 * 60 * 1000;
const int _realEpochFloorMs = 1000000000000;

/// 依後端權威欄位、時間線的評價請求與完成事件、會話接替關係及本頁樂觀基準，
/// 判斷目前仍在等待統籌評價的成員會話 ID 集合；統籌本人一律不列入。
///
/// 收尾與相容規則：
/// 1. 佇列延遲送達的回顯系統通知（`notice: true`，「已通知统筹评价成员」）不視為新請求起點，避免晚於統籌實際評價時覆蓋時間戳。
/// 2. 成員重新連線或恢復更換會話 ID 後，透過 [sessionReplacements]（`oldId -> newId`）與成員名稱將歷史請求與評價歸併為同一位成員。
/// 3. 新版後端提供 `member.pendingReview` 權威狀態時優先採用；舊版後端或歷史卡住事件超過 [pendingReviewMaxAgeMs]（2 小時）自動收尾。
Set<String> pendingReviewMembers(
  List<TeamEvent> events,
  List<TeamMember> members, {
  Map<String, int> localPendingBaseCount = const {},
  Map<String, String> sessionReplacements = const {},
  int? nowMs,
}) {
  final bySid = <String, TeamMember>{};
  final nameCounts = <String, int>{};
  for (final member in members) {
    if (member.isAnyLeadershipSeat || member.sessionId.isEmpty) continue;
    bySid[member.sessionId] = member;
    if (member.displayName.isNotEmpty) {
      nameCounts[member.displayName] = (nameCounts[member.displayName] ?? 0) + 1;
    }
  }
  if (bySid.isEmpty) return const <String>{};

  final byUniqueName = <String, String>{
    for (final member in bySid.values)
      if (nameCounts[member.displayName] == 1) member.displayName: member.sessionId,
  };

  String? resolveMemberSid(String? rawSid, {String? memberName}) {
    if (rawSid != null && rawSid.isNotEmpty) {
      var cur = rawSid;
      for (var hop = 0; hop < 32; hop++) {
        if (bySid.containsKey(cur)) return cur;
        final next = sessionReplacements[cur];
        if (next == null || next.isEmpty || next == cur) break;
        cur = next;
      }
      if (bySid.containsKey(cur)) return cur;
    }
    if (memberName != null && memberName.isNotEmpty) {
      return byUniqueName[memberName];
    }
    return null;
  }

  final resolvedBaseCount = <String, int>{};
  localPendingBaseCount.forEach((rawSid, count) {
    final sid = resolveMemberSid(rawSid);
    if (sid == null) return;
    final prev = resolvedBaseCount[sid];
    if (prev == null || count > prev) resolvedBaseCount[sid] = count;
  });

  final resolvedPairs = <(String, String)>{};
  final openRequest = <String, ({String requestId, int requestedAt})>{};
  var latestTimelineMs = 0;
  for (final member in bySid.values) {
    final reviewedAt = member.latestReview?.createdAt ?? 0;
    if (reviewedAt > latestTimelineMs) latestTimelineMs = reviewedAt;
  }

  final ordered = [...events]..sort((a, b) => a.seq.compareTo(b.seq));
  for (final ev in ordered) {
    if (ev.createdAt > latestTimelineMs) latestTimelineMs = ev.createdAt;
    if (ev.kind != 'system') continue;
    if (ev.reviewRequestId != null && ev.reviewMembers.isNotEmpty) {
      // 佇列送達回顯事件（`notice: true`，「已通知统筹评价成员」）不是新發起的評價請求，不可推遲或重新標記等待中。
      if (ev.isLeaderNotice) continue;
      final reqId = ev.reviewRequestId!;
      for (final rawSid in ev.reviewMembers) {
        final sid = resolveMemberSid(rawSid);
        if (sid == null || resolvedPairs.contains((reqId, sid))) continue;
        final prev = openRequest[sid];
        if (prev == null || ev.createdAt >= prev.requestedAt) {
          openRequest[sid] = (requestId: reqId, requestedAt: ev.createdAt);
        }
      }
      continue;
    }
    if (ev.reviewId != null) {
      final sid = resolveMemberSid(ev.reviewMemberSessionId, memberName: ev.reviewMemberName);
      if (sid == null) continue;
      final doneReqId = ev.completedReviewRequestId;
      if (doneReqId != null && doneReqId.isNotEmpty) {
        resolvedPairs.add((doneReqId, sid));
      }
      final open = openRequest[sid];
      if (open != null && (doneReqId == open.requestId || ev.createdAt >= open.requestedAt)) {
        resolvedPairs.add((open.requestId, sid));
        openRequest.remove(sid);
      }
    }
  }

  int referenceNowFor(int requestedAt) {
    if (nowMs != null) return nowMs;
    if (requestedAt >= _realEpochFloorMs) {
      return math.max(latestTimelineMs, clock.now().millisecondsSinceEpoch);
    }
    return latestTimelineMs;
  }

  bool isExpired(int requestedAt) {
    final ref = referenceNowFor(requestedAt);
    return ref > requestedAt && ref - requestedAt > pendingReviewMaxAgeMs;
  }

  final out = <String>{};
  for (final member in bySid.values) {
    final sid = member.sessionId;
    final baseCount = resolvedBaseCount[sid];
    if (baseCount != null && member.reviewCount <= baseCount) {
      out.add(sid);
      continue;
    }
    if (member.hasPendingReviewField) {
      if (!member.pendingReview) continue;
      final pendingAt = member.pendingReviewAt;
      if (pendingAt != null) {
        final latest = member.latestReview;
        if (latest != null && latest.createdAt >= pendingAt) continue;
        if (isExpired(pendingAt)) continue;
      }
      out.add(sid);
      continue;
    }
    final open = openRequest[sid];
    if (open == null) continue;
    final latest = member.latestReview;
    if (latest != null && latest.createdAt >= open.requestedAt) continue;
    if (isExpired(open.requestedAt)) continue;
    out.add(sid);
  }
  return out;
}

/// 單筆評價分數寫法（百分制，如 `85 分`）。
String formatReviewScore(int score) => '$score 分';

/// 平均分寫法（整數不帶小數，否則保留一位小數）。
String formatReviewAverage(double average) =>
    (average - average.roundToDouble()).abs() < 0.05 ? average.round().toString() : average.toStringAsFixed(1);

/// 評價時間寫法（照本地時區顯示 `MM-DD HH:mm`，跨年加年份）。
String formatReviewTime(int createdAtMs, {DateTime? now, DateTime Function(int ms)? toLocal}) {
  if (createdAtMs <= 0) return '';
  final dt = (toLocal ?? (ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toLocal())(createdAtMs);
  final ref = now ?? clock.now();
  String two(int n) => n < 10 ? '0$n' : '$n';
  final md = '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  return dt.year == ref.year ? md : '${dt.year}-$md';
}

/// 按下「请求评价」後的簡明回饋文字（區分已送出、部分已在等待、全部已在等待）。
String reviewRequestFeedback(TeamReviewRequestResult result, TeamSummary summary, {TeamMember? target}) {
  String nameOf(String sid) => summary.memberBySession(sid)?.displayName ?? sid;
  if (target != null) {
    if (result.requestedMembers.isNotEmpty) return '已请求统筹评价「${target.displayName}」';
    if (result.pendingMembers.isNotEmpty) return '「${target.displayName}」已在等待统筹评价，无需重复请求';
    return '未发送评价请求';
  }
  final reqCount = result.requestedMembers.length;
  final pendingNames = [for (final sid in result.pendingMembers) nameOf(sid)];
  if (reqCount == 0) {
    if (pendingNames.isEmpty) return '当前没有可评价的成员';
    if (pendingNames.length == 1) return '「${pendingNames.first}」已在等待统筹评价，无需重复请求';
    return '全部成员均在等待统筹评价，无需重复请求';
  }
  if (pendingNames.isEmpty) {
    return '已请求统筹评价全部成员（$reqCount 位）';
  }
  final skipped = pendingNames.length <= 2 ? pendingNames.map((n) => '「$n」').join('、') : '${pendingNames.length} 位成员';
  return '已请求统筹评价 $reqCount 位成员（$skipped已在等待评价，未重复发送）';
}

/// 在輸入框 @ 休假中成員時顯示的提示文案。
const teamVacationMentionHint = '该成员休假中，发送后会唤醒它，但不会销假';

/// 將 UTC 毫秒轉為當地（或測試指定 [utcOffset]）日期時間；指定 [utcOffset] 時回傳的 DateTime
/// 以 UTC 欄位承載目標時區的年／月／日／時／分，方便固定時區與跨日測試。
DateTime vacationUtcToLocal(int utcMs, {Duration? utcOffset}) {
  final utc = DateTime.fromMillisecondsSinceEpoch(utcMs, isUtc: true);
  return utcOffset != null ? utc.add(utcOffset) : utc.toLocal();
}

/// 將當地日期（`YYYY-MM-DD`）與時間（`HH:mm`，亦接受中文輸入法打出的全形「：」）換算為後端儲存的 UTC 毫秒；
/// 格式不合或無效日期時傳回 null。
int? parseVacationLocalInput(String dateText, String timeText, {Duration? utcOffset}) {
  final dateMatch = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})$').firstMatch(dateText.trim());
  final timeMatch = RegExp(r'^(\d{1,2})[:：](\d{2})$').firstMatch(timeText.trim());
  if (dateMatch == null || timeMatch == null) return null;
  final y = int.parse(dateMatch.group(1)!);
  final m = int.parse(dateMatch.group(2)!);
  final d = int.parse(dateMatch.group(3)!);
  final hh = int.parse(timeMatch.group(1)!);
  final mm = int.parse(timeMatch.group(2)!);
  return vacationLocalPartsToUtcMs(year: y, month: m, day: d, hour: hh, minute: mm, utcOffset: utcOffset);
}

/// 將當地日期與時間分量換算為後端儲存的 UTC 毫秒；無效日期或時間傳回 null。
int? vacationLocalPartsToUtcMs({
  required int year,
  required int month,
  required int day,
  required int hour,
  required int minute,
  Duration? utcOffset,
}) {
  if (month < 1 || month > 12 || day < 1 || day > 31 || hour < 0 || hour > 23 || minute < 0 || minute > 59) {
    return null;
  }
  if (utcOffset != null) {
    final shifted = DateTime.utc(year, month, day, hour, minute);
    if (shifted.year != year || shifted.month != month || shifted.day != day) return null;
    return shifted.subtract(utcOffset).millisecondsSinceEpoch;
  }
  final local = DateTime(year, month, day, hour, minute);
  if (local.year != year || local.month != month || local.day != day || local.hour != hour || local.minute != minute) {
    return null;
  }
  return local.toUtc().millisecondsSinceEpoch;
}

/// 格式化日期分量為 `YYYY-MM-DD`。
String formatVacationDate(int year, int month, int day) {
  String two(int n) => n < 10 ? '0$n' : '$n';
  return '${year.toString().padLeft(4, '0')}-${two(month)}-${two(day)}';
}

/// 格式化時間分量為 `HH:mm`。
String formatVacationTime(int hour, int minute) {
  String two(int n) => n < 10 ? '0$n' : '$n';
  return '${two(hour)}:${two(minute)}';
}

/// 將 UTC 毫秒格式化為休假回歸輸入欄的當地日期與時間（`YYYY-MM-DD` 與 `HH:mm`）。
({String date, String time}) formatVacationInputs(int utcMs, {Duration? utcOffset}) {
  final dt = vacationUtcToLocal(utcMs, utcOffset: utcOffset);
  return (date: formatVacationDate(dt.year, dt.month, dt.day), time: formatVacationTime(dt.hour, dt.minute));
}

/// 格式化休假回歸時間（照本機時區或 [utcOffset]：同日「今天 HH:mm」，跨日同年「MM-DD HH:mm」，跨年「YYYY-MM-DD HH:mm」）。
String formatVacationReturnTime(int utcMs, {DateTime? nowLocal, Duration? utcOffset}) {
  final dt = vacationUtcToLocal(utcMs, utcOffset: utcOffset);
  final ref = nowLocal ?? (utcOffset != null ? clock.now().toUtc().add(utcOffset) : clock.now());
  String two(int n) => n < 10 ? '0$n' : '$n';
  final hm = '${two(dt.hour)}:${two(dt.minute)}';
  if (dt.year == ref.year && dt.month == ref.month && dt.day == ref.day) {
    return '今天 $hm';
  }
  if (dt.year == ref.year) {
    return '${two(dt.month)}-${two(dt.day)} $hm';
  }
  return '${dt.year}-${two(dt.month)}-${two(dt.day)} $hm';
}

/// 成員休假狀態文字：「休假中 · <當地時間> 回归」或「休假中 · 需手动销假」。
String vacationStatusText(TeamMemberVacation vacation, {DateTime? nowLocal, Duration? utcOffset}) {
  final until = vacation.until;
  if (until == null) return '休假中 · 需手动销假';
  return '休假中 · ${formatVacationReturnTime(until, nowLocal: nowLocal, utcOffset: utcOffset)} 回归';
}

/// 開啟休假時預設帶入的回歸時間（UTC 毫秒）：若成員額度已用完且知道未來的重置時間則自動帶入，否則為 null（手動銷假）。
int? defaultVacationUntil(TeamMember member, {int? nowMs}) {
  final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  final quota = member.quota;
  if (quota != null && (quota.exhausted || member.isQuotaExhausted)) {
    final reset = quota.resetsAt;
    if (reset != null && reset > now) return reset;
  }
  final limits = member.cliStatus?.limits;
  if (limits != null) {
    int? latestReset;
    for (final limit in limits) {
      if (limit.usedPercent >= 100 && limit.resetsAt != null) {
        // cliStatus.limits 的 resetsAt 為秒，換算為毫秒。
        final ms = limit.resetsAt! < 100000000000 ? limit.resetsAt! * 1000 : limit.resetsAt!;
        if (ms > now && (latestReset == null || ms > latestReset)) {
          latestReset = ms;
        }
      }
    }
    if (latestReset != null) return latestReset;
  }
  return null;
}

// ── 統籌休假與臨時統籌代理 ──

/// 交接說明最大字數（Unicode 字元數）。
const leaderHandoffNoteMaxChars = 4000;

/// 全員休假提示文案（第 6、9 節）。
const teamAllMembersOnVacationText = '当前没有可接任务的成员';

/// 到期但臨時統籌正在工作時的提示文案（第 5 節）。
const leaderReturnOverdueBusyText = '已到回归时间；临时统筹正在工作，请在本轮结束后重试';

/// 後端是否宣告支援統籌休假與臨時統籌（`/api/v1/info` 的 `capabilities.teamLeaderLeave == true`）。
bool teamLeaderLeaveSupported(Map<String, Object?> capabilities) => capabilities['teamLeaderLeave'] == true;

/// 檢查交接說明字數（Unicode 字元數，上限 4000 字；合法回 null）。
String? leaderHandoffNoteError(String text) =>
    text.runes.length > leaderHandoffNoteMaxChars ? '交接说明最多 $leaderHandoffNoteMaxChars 字' : null;

/// 阻擋項目的簡體中文說明（優先採用後端回傳的 `text`，空值時照契約第 7 節代碼對應）。
String leaderBlockerText(TeamLeaderBlocker blocker) {
  final trimmed = blocker.text.trim();
  if (trimmed.isNotEmpty) return trimmed;
  return switch (blocker.code) {
    'activeTurn' => '当前轮次尚未结束',
    'backgroundCommand' => '仍有后台命令在运行',
    'approval' => '等待批准或回答',
    'typing' => '存在未发送的输入',
    'sending' => '消息正在发送',
    'partial' => '消息尚未完整送达',
    'groupStarted' => '分段消息尚未发送完毕',
    'draftWriting' => '正在撰写交接说明',
    _ => '尚未确认会话空闲',
  };
}

/// 若錯誤為 409 `leader_busy`，解析主文案與全部阻擋原因清單；否則回 null。
TeamLeaderBusyError? parseLeaderBusyError(Object error, {bool isReturn = false}) {
  if (error is! ApiError || error.body is! Map) return null;
  final body = (error.body as Map).cast<String, dynamic>();
  if (body['code'] != 'leader_busy') return null;
  final rawBlockers = body['blockers'];
  final blockers = [
    if (rawBlockers is List)
      for (final raw in rawBlockers)
        if (raw is Map) TeamLeaderBlocker.fromJson(raw.cast<String, dynamic>()),
  ];
  final msg = _as<String>(body['error'])?.trim();
  return TeamLeaderBusyError(
    message: (msg != null && msg.isNotEmpty) ? msg : (isReturn ? '临时统筹正在工作，请在本轮结束后重试' : '统筹正在工作，请在本轮结束后重试'),
    blockers: blockers,
  );
}

/// 依契約第 7 節將統籌休假相關 API 錯誤轉換為使用者可見簡體中文文案。
String leaderLeaveFailureMessage(Object error, {bool isReturn = false, String fallbackAction = '提交'}) {
  final busy = parseLeaderBusyError(error, isReturn: isReturn);
  if (busy != null) return busy.message;
  final code = apiErrorCode(error);
  if (error is ApiError && error.message.trim().isNotEmpty && code == null) {
    return error.message.trim();
  }
  final serverMsg = error is ApiError ? error.message.trim() : '';
  return switch (code) {
    'invalid_input' => serverMsg.isNotEmpty ? serverMsg : '请求参数格式有误',
    'invalid_until' => serverMsg.isNotEmpty ? serverMsg : '回归时间必须晚于当前时间',
    'unsupported_launch' => serverMsg.isNotEmpty ? serverMsg : '所选 CLI 不支持这组启动选项',
    'not_effective_leader' => serverMsg.isNotEmpty ? serverMsg : '当前会话没有此项交接权限',
    'leave_not_found' => serverMsg.isNotEmpty ? serverMsg : '未找到对应的休假任期',
    'draft_not_found' => serverMsg.isNotEmpty ? serverMsg : '未找到对应的交接说明草稿',
    'control_required' => serverMsg.isNotEmpty ? serverMsg : '请先取得本设备的输入权',
    'stale_revision' => serverMsg.isNotEmpty ? serverMsg : '交接内容已变化，请刷新后重试',
    'request_conflict' => serverMsg.isNotEmpty ? serverMsg : '同一请求的内容已变化，请重新操作',
    'leave_in_progress' => serverMsg.isNotEmpty ? serverMsg : '已有交接正在进行',
    'launch_failed' => serverMsg.isNotEmpty ? serverMsg : '无法启动临时统筹会话，请检查工作目录或会话连接数',
    'handoff_failed' => serverMsg.isNotEmpty ? serverMsg : '未能完成交接，仍由交接前的统筹当值',
    'handoff_timeout' => serverMsg.isNotEmpty ? serverMsg : '候任统筹未在期限内确认交接包',
    'nested_leave' => serverMsg.isNotEmpty ? serverMsg : '临时统筹不能休假',
    'quota_exhausted' => serverMsg.isNotEmpty ? serverMsg : '当前额度不足，可手动填写或留空',
    'archived' => serverMsg.isNotEmpty ? serverMsg : '团队已归档',
    _ => teamFailure(error, fallbackAction),
  };
}

/// 依第 7 節契約將任期階段（含進行中與已結束終態）轉換為簡體中文顯示標籤。
String leaderTermPhaseLabel(String phase) => switch (phase) {
  'handingOver' => '正在交接 · 候任确认中',
  'returning' => '正在交接 · 等待原统筹确认回归',
  'active' => '休假中，由临时统筹代理',
  'returned' => '已销假，原统筹已恢复当值',
  'failed' => '交接失败，已回滚',
  'archived' => '已归档关闭',
  _ => phase,
};

/// 取得 `lastResult` 可直接顯示的簡體中文原因（優先後端 `error`，空時依 `code` 查第 7 節對照文案）。
String leaderLastResultMessage(TeamLeaderLastResult last) {
  final msg = last.error.trim();
  if (msg.isNotEmpty) return msg;
  if (last.code.isEmpty) return '';
  return leaderLeaveFailureMessage(ApiError('', 409, {'code': last.code}));
}

/// 壓縮摘要的狀態／時間／未涵蓋輪數說明文字。
String formatCompactSummaryMeta(TeamCompactSummary summary, {DateTime? nowLocal, Duration? utcOffset}) {
  switch (summary.status) {
    case 'available':
      final timeText = summary.at != null && summary.at! > 0
          ? '压缩于 ${formatVacationReturnTime(summary.at!, nowLocal: nowLocal, utcOffset: utcOffset)}'
          : '已取得压缩摘要';
      final turns = summary.uncoveredTurns;
      final turnText = (summary.countExact && turns != null) ? '之后有 $turns 轮未包含' : '后续轮数未知';
      final tail = summary.truncated ? ' · 摘要已截短' : '';
      return '$timeText；$turnText$tail';
    case 'notFound':
      return '未取得此会话的压缩摘要';
    case 'unsupported':
      return '当前 CLI 暂不支持读取压缩摘要';
    case 'unreadable':
      return '在可读取的记录范围内未找到摘要';
    default:
      return '未取得此会话的压缩摘要';
  }
}

/// 原統籌是否處於休假代理中（非當值統籌席，後端拒絕直接發送給原統籌並回 409「统筹休假中」）。
bool isPrimaryLeaderOnVacation(TeamMember member, TeamSummary? summary) {
  if (!member.isPrimaryLeader) return false;
  if (summary?.leaderVacation?.isActive == true) return true;
  if (member.liveState == 'vacation' || member.vacation != null) return true;
  return false;
}

/// 在輸入框 `@原统筹` 時顯示的提示文案（對應後端指定非當值原統籌回 409「统筹休假中」）。
const teamPrimaryLeaderVacationMentionHint = '原统筹休假中，不能直接发送消息给原统筹；请直接发给当前当值的临时统筹或 @其他成员。';

/// 判斷後端 409 錯誤是否確實為「統籌輸入權被其他裝置佔用／尚未取得」。
/// 結構化錯誤碼僅認 `control_required`；舊後端未帶 `code` 時僅比對 `LeaderControlDenial` 文案，
/// 絕不將「统筹休假中」「该统筹不在当值」「团队已归档」等業務 409 誤判為輸入權被拒。
bool isLeaderControlDeniedError(ApiError error) {
  if (error.status != 409) return false;
  final code = apiErrorCode(error);
  if (code != null) return code == 'control_required';
  final msg = error.message;
  final hasControlWord = msg.contains('输入权') || msg.contains('控制权');
  if (!hasControlWord) return false;
  return msg.contains('切换到这台') || msg.contains('尚未取得') || msg.contains('保留') || msg.contains('属于其他设备');
}

/// 檢查本次團隊發送的目標是否為非當值的統籌席位（或交接凍結中無當值統籌）；
/// 若不可直接發送則回傳簡體中文提示並於送出前攔截，允許發送或舊後端時回 null。
String? inactiveLeaderSendError(TeamMember? target, TeamSummary? summary, {required bool mentioned}) {
  if (summary == null) return null;
  if (!mentioned && target == null && summary.leaderVacation?.isTransitioning == true) {
    return '正在交接，请稍后再发给统筹，或 @成员 直接沟通';
  }
  if (target == null || !target.isLeadershipSeat) return null;
  final hasLeaveModel = summary.hasLeadershipFields || target.hasEffectiveLeaderField || summary.leaderVacation != null;
  if (!hasLeaveModel) return null;
  if (isMemberEffectiveLeader(target, summary)) return null;
  if (isPrimaryLeaderOnVacation(target, summary)) return teamPrimaryLeaderVacationMentionHint;
  if (summary.leaderVacation?.isTransitioning == true) return '正在交接，该统筹当前不在当值，不能直接发送';
  return '该统筹不在当值，不能直接发送';
}

/// 依臨時統籌所選 CLI 與 [StartOptions] 組裝 `POST /leader-leave` 啟動選項欄位：
/// 選預設值（`default`／`auto`）時省略該欄，非預設時送出語意欄位（含 `speed`）及與成員啟動一致的 `args`。
Map<String, Object?> leaderLeaveLaunchPayload({
  required String agent,
  required StartOptions start,
  String? profileId,
  Map<String, int> defaultContextWindows = const {},
}) {
  final chosenProfile = profileId?.trim();
  final launchArgs = startArgs(agent, start);
  final explicitWindow = start.contextWindow;
  final contextWindow = (explicitWindow != null && explicitWindow > 0)
      ? explicitWindow
      : (agent == 'agy' && (defaultContextWindows['agy'] ?? 0) > 0 ? defaultContextWindows['agy'] : null);
  return <String, Object?>{
    'agent': agent,
    if (chosenProfile != null && chosenProfile.isNotEmpty) 'profileId': chosenProfile,
    if (start.model.isNotEmpty && start.model != 'default') 'model': start.model,
    if (start.effort.isNotEmpty && start.effort != 'auto') 'effort': start.effort,
    if (start.mode.isNotEmpty && start.mode != 'default') 'approvalMode': start.mode,
    if (start.speed.isNotEmpty && start.speed != 'auto') 'speed': start.speed,
    'contextWindow': ?contextWindow,
    if (launchArgs.isNotEmpty) 'args': launchArgs,
  };
}

/// 成員是否為目前實際當值的統籌（依 `isEffectiveLeader` 或 `effectiveLeaderSessionId` 判定，不由席位推導）。
bool isMemberEffectiveLeader(TeamMember member, TeamSummary summary) {
  if (summary.effectiveLeaderSessionId != null && summary.effectiveLeaderSessionId!.isNotEmpty) {
    return member.sessionId == summary.effectiveLeaderSessionId;
  }
  if (member.hasEffectiveLeaderField) return member.isEffectiveLeader;
  if (summary.hasLeadershipFields && summary.leaderVacation?.isTransitioning == true) return false;
  return member.isEffectiveLeader;
}

/// 畫面外另一統籌席位在待處理審批／卡片上的標題（不重複拼接「临时统筹」／「原统筹」）。
String leaderPendingMemberTitle(TeamMember? member) {
  if (member == null) return '已移出的成员';
  if (member.isDeputyLeader) {
    if (member.displayName.isEmpty || member.displayName == '临时统筹') return '临时统筹';
    return '${member.displayName} · 临时统筹';
  }
  if (member.isPrimaryLeader) {
    if (member.displayName.isEmpty || member.displayName == '统筹' || member.displayName == '原统筹') return '原统筹';
    return '${member.displayName} · 原统筹';
  }
  return member.displayName;
}

/// 統籌休假期間原統籌／臨時統籌在卡片上的精簡席位狀態徽章（不含名稱前綴；「当值」依當值權限判定，不由席位推導）。
String? leaderSeatBadgeText(TeamMember member, TeamSummary summary) {
  final vac = summary.leaderVacation;
  final effective = isMemberEffectiveLeader(member, summary);
  if (member.leadershipSeatArchived) return '已封存';
  if (member.isDeputyLeader) {
    if (vac?.isHandingOver == true) return '确认中';
    if (vac?.isReturning == true) return '交接中';
    if (effective) return '当值';
    return '已卸任';
  }
  if (member.isPrimaryLeader && vac != null) {
    if (vac.isHandingOver) return '交接中';
    if (vac.isReturning) return '回归中';
    return '休假中';
  }
  return null;
}

/// 成員列與詳情標題的顯示名稱：只寫「名稱」與身分標籤（「临时统筹」「原统筹」「统筹」），不帶狀態，不重複拼接前綴。
String leaderSeatDisplayTitle(TeamMember member, TeamSummary summary, {required bool canLeaderLeave}) {
  if (canLeaderLeave) {
    if (member.isDeputyLeader) {
      return member.displayName == '临时统筹' ? '临时统筹' : '${member.displayName} · 临时统筹';
    }
    if (member.isPrimaryLeader && summary.leaderVacation != null) {
      if (member.displayName == '统筹' || member.displayName == '原统筹') return '原统筹';
      return '${member.displayName} · 原统筹';
    }
  }
  if (member.isPrimaryLeader && member.displayName != '统筹') {
    return '${member.displayName} · 统筹';
  }
  return member.displayName;
}

/// 統籌席位在「统筹休假／临时统筹代理」區塊或原統籌休假列上的詳細說明文字。
String? leaderSeatStatusLine(TeamMember member, TeamSummary summary, {DateTime? nowLocal, Duration? utcOffset}) {
  final vac = summary.leaderVacation;
  final effective = isMemberEffectiveLeader(member, summary);
  if (member.leadershipSeatArchived) return '代理任期已结束 · 已封存';
  if (member.isDeputyLeader) {
    if (vac?.isHandingOver == true) return '正在交接 · 候任确认中';
    if (vac?.isReturning == true) return '正在交接 · 等待原统筹确认回归';
    if (effective) return '当前当值，代理团队协作';
    return '代理任期已结束';
  }
  if (member.isPrimaryLeader && vac != null) {
    if (vac.isHandingOver) return '正在交接 · 等待临时统筹确认';
    if (vac.isReturning) return '正在交接 · 等待原统筹确认回归';
    final untilText = vac.until == null
        ? '需手动销假'
        : '${formatVacationReturnTime(vac.until!, nowLocal: nowLocal, utcOffset: utcOffset)} 回归';
    return '休假中，由临时统筹代理 · $untilText';
  }
  return null;
}

/// 判斷已載入的任期詳情是否與團隊摘要 `leaderVacation` 不一致（過期須自動刷新）。
/// `GET L/{termId}` 的 `termId`、`phase`、
/// `revision`、`until` 必須與摘要一致。
bool isLeaderTermDetailStale(TeamLeaderTermDetail detail, TeamLeaderVacation? vac) {
  if (vac == null || vac.id.isEmpty) return true;
  if (detail.termId != vac.id) return true;
  if (detail.phase != vac.phase) return true;
  if (detail.revision != vac.revision) return true;
  if (detail.until != vac.until) return true;
  if (vac.isHandoffReadyOrLater && detail.handoff == null) return true;
  if (detail.handoff != null && vac.handoffRevision > 0 && detail.handoff!.revision != vac.handoffRevision) {
    return true;
  }
  return false;
}

/// 判斷失敗是否為 409 `stale_revision` 衝突（收到時須先重讀伺服器狀態核對是否已達預期結果）。
bool isLeaderLeaveStaleRevisionError(Object error) =>
    error is ApiError && error.status == 409 && apiErrorCode(error) == 'stale_revision';

/// 判斷失敗是否為 409 `leave_in_progress` 衝突。
bool isLeaderLeaveInProgressError(Object error) =>
    error is ApiError && error.status == 409 && apiErrorCode(error) == 'leave_in_progress';

/// 判斷失敗是否為 409 `request_conflict`（同一 `requestId` 但內容與先前已受理請求不同）。
bool isLeaderLeaveRequestConflictError(Object error) =>
    error is ApiError && error.status == 409 && apiErrorCode(error) == 'request_conflict';

/// 產生與伺服器版本號無關的使用者操作意圖鍵（同一對話框存活期間沿用同一個 `requestId`）。
String leaderLeaveGenerateIntentKey({required String direction, String? termId}) => 'gen|$direction|${termId ?? ''}';

/// 產生與伺服器版本號無關的交接說明保存意圖鍵。
String leaderLeaveSaveDraftIntentKey({required String direction, String? termId, required String text}) =>
    'save|$direction|${termId ?? ''}|$text';

/// 產生與伺服器版本號無關的開始休假意圖鍵（僅由使用者選擇的參數與正文決定，不含 epoch／draftRevision）。
String leaderLeaveStartIntentKey({
  required int? until,
  required String agent,
  required String? profileId,
  required StartOptions start,
  required String noteText,
}) => [
  'start',
  until,
  agent,
  profileId?.trim() ?? '',
  start.mode,
  start.model,
  start.effort,
  start.speed,
  start.contextWindow ?? '',
  noteText.trim(),
].join('|');

/// 產生與伺服器版本號無關的銷假意圖鍵（不含 epoch／vacation.revision／draftRevision）。
String leaderLeaveReturnIntentKey({required String termId, required String noteText}) =>
    'return|$termId|${noteText.trim()}';

/// 產生與伺服器版本號無關的修改回歸時間意圖鍵（不含 expectedRevision）。
String leaderLeavePatchUntilIntentKey({required String termId, required int? until}) => 'patch|$termId|$until';

/// 409 `stale_revision` 重讀對帳：確認交接說明手動保存是否已達預期結果。
bool isLeaderDraftSaveApplied(
  TeamLeaderHandoffDraft? latest, {
  required String expectedText,
  required int priorRevision,
}) {
  if (latest == null || !latest.isReady) return false;
  if (latest.revision <= 0 || latest.revision < priorRevision) return false;
  return (latest.text ?? '') == expectedText;
}

/// 409 `stale_revision` 重讀對帳：確認「请统筹撰写交接说明」是否已成功進入撰寫狀態。
bool isLeaderDraftGenerateApplied(TeamLeaderHandoffDraft? latest, {required int priorRevision}) =>
    latest != null && latest.isWriting && latest.revision > priorRevision;

/// 409 重讀對帳：僅在伺服器回傳的 `startRequestId` 與本次送出的 `requestId` 完全一致時才判為成功，
/// 避免將另一台裝置開啟的休假任期誤判為本次操作已套用。
TeamLeaderLeaveStartResult? matchStartedLeaderLeave(
  TeamSummary? latest, {
  required String requestId,
  required String? priorTermId,
  required int priorEpoch,
}) {
  final vac = latest?.leaderVacation;
  if (latest == null || vac == null || vac.id.isEmpty) return null;
  if (requestId.isEmpty || vac.startRequestId != requestId) return null;
  if (vac.id == priorTermId) return null;
  if (!vac.isHandingOver && !vac.isActive) return null;
  if (latest.leadershipEpoch < priorEpoch) return null;
  return TeamLeaderLeaveStartResult(
    termId: vac.id,
    phase: vac.phase,
    revision: vac.revision,
    leadershipEpoch: latest.leadershipEpoch,
  );
}

/// 409 `stale_revision` 重讀對帳：確認銷假是否已達預期結果（已進入 `returning` 或已恢復原席當值）。
TeamLeaderLeaveStartResult? matchReturnedLeaderLeave(
  TeamSummary? latest, {
  required String termId,
  required int priorEpoch,
  required int priorRevision,
}) {
  if (latest == null) return null;
  final vac = latest.leaderVacation;
  if (vac != null && vac.id == termId && vac.isReturning) {
    return TeamLeaderLeaveStartResult(
      termId: termId,
      phase: vac.phase,
      revision: vac.revision,
      leadershipEpoch: latest.leadershipEpoch,
    );
  }
  if (vac == null && latest.leadershipEpoch > priorEpoch) {
    return TeamLeaderLeaveStartResult(
      termId: termId,
      phase: 'returned',
      revision: priorRevision,
      leadershipEpoch: latest.leadershipEpoch,
    );
  }
  return null;
}

/// 409 `stale_revision` 重讀對帳：確認修改回歸時間是否已達預期結果。
TeamLeaderVacation? matchUpdatedLeaderLeaveUntil(
  TeamSummary? latest, {
  required String termId,
  required int? expectedUntil,
  required int priorRevision,
}) {
  final vac = latest?.leaderVacation;
  if (vac == null || vac.id != termId || !vac.isActive) return null;
  if (vac.until != expectedUntil) return null;
  if (vac.revision <= priorRevision) return null;
  return vac;
}

/// 取得對應目前任期且發生於回歸時間之後的到期忙碌阻擋清單（不同任期、過期詳情或早於回歸時間的舊結果一律忽略）。
List<TeamLeaderBlocker> overdueReturnBlockers(TeamSummary summary, TeamLeaderTermDetail? detail) {
  final vac = summary.leaderVacation;
  if (vac == null || !vac.isActive || vac.until == null) return const [];
  if (detail == null || isLeaderTermDetailStale(detail, vac)) return const [];
  final last = detail.lastResult;
  if (last == null || last.code != 'leader_busy' || last.at < vac.until!) return const [];
  return last.blockers;
}

/// 檢查統籌休假是否已到回歸時間但臨時統籌仍在當值工作（須先到達回歸時間，且只核對與摘要一致且晚於回歸時間的 `lastResult`）。
bool isLeaderReturnOverdue(TeamSummary summary, {TeamLeaderTermDetail? detail, int? nowMs}) {
  final vac = summary.leaderVacation;
  if (vac == null || !vac.isActive) return false;
  final until = vac.until;
  if (until == null) return false;
  final now = nowMs ?? clock.now().millisecondsSinceEpoch;
  if (now < until) return false;
  if (detail != null &&
      !isLeaderTermDetailStale(detail, vac) &&
      detail.lastResult?.code == 'leader_busy' &&
      detail.lastResult!.at >= until) {
    return true;
  }
  final deputy = summary.actingLeaderMember;
  return deputy != null && (deputy.isWorking || deputy.queueLength > 0 || deputy.pendingApprovals > 0);
}

/// 當值統籌的會話是否已結束（側欄右鍵選單與團隊分頁入口共用同一規則：已結束時不顯示統籌休假／銷假入口）。
bool isEffectiveLeaderSessionEnded(TeamSummary summary, {List<Session>? sessions}) {
  final leader = summary.connectedLeaderMember;
  if (leader == null || leader.isStandby || leader.sessionId.startsWith('pending:')) return false;
  if (leader.isEnded || leader.status == 'exited') return true;
  if (sessions != null) {
    for (final session in sessions) {
      if (session.id == leader.sessionId) return !session.running;
    }
  }
  return false;
}

/// 判斷成員是否應歸入「已休假」折疊分組：包含一般成員休假中，以及統籌休假生效期間的原統籌。
bool isMemberInVacationGroup(TeamMember member, TeamSummary summary, {bool canLeaderLeave = false}) =>
    member.isOnVacation || (canLeaderLeave && member.isPrimaryLeader && summary.leaderVacation?.isActive == true);

/// 將團隊成員依休假狀態分為在崗與已休假兩組，各自維持原本順序。
({List<TeamMember> onDuty, List<TeamMember> onVacation}) splitTeamMembersByVacation(
  Iterable<TeamMember> members,
  TeamSummary summary, {
  bool canLeaderLeave = false,
}) {
  final onDuty = <TeamMember>[];
  final onVacation = <TeamMember>[];
  for (final member in members) {
    if (isMemberInVacationGroup(member, summary, canLeaderLeave: canLeaderLeave)) {
      onVacation.add(member);
    } else {
      onDuty.add(member);
    }
  }
  return (onDuty: onDuty, onVacation: onVacation);
}

/// 統計已休假分組內處於等待批准或受阻狀態的成員數（供折疊時顯示警示提醒，避免漏看）。
({int waitingApproval, int blocked, int total, bool destructive}) vacationGroupAlerts(Iterable<TeamMember> onVacation) {
  var waitingApproval = 0;
  var blocked = 0;
  var total = 0;
  for (final member in onVacation) {
    final waiting = member.isWaitingApproval;
    final isBlocked = member.isBlocked;
    if (waiting) waitingApproval++;
    if (isBlocked) blocked++;
    if (waiting || isBlocked) total++;
  }
  return (waitingApproval: waitingApproval, blocked: blocked, total: total, destructive: blocked > 0);
}

/// 「已休假（N）」可折疊分組列的無障礙讀屏標籤。
String vacationGroupSemanticsLabel(int count, {required bool open, int alertCount = 0}) {
  if (open) return '已休假（$count），已展开，点击收起';
  if (alertCount > 0) return '已休假（$count），已折叠，$alertCount 人需处理，点击展开';
  return '已休假（$count），已折叠，点击展开';
}
