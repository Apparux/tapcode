// 團隊統籌會話頁的純函式：團隊頁直接共用統籌的會話頁版面，在狀態列補上團隊資訊並將成員工作畫成可展開的卡片：
// - 成員的工作在統籌的對話裡畫成像子代理那樣的小卡片（[teamWorkCards]）：一張卡是一個任務（照事件的 task ID），或你 @ 成員
//   直接發的一則訊息（照 `user_msg` 的收件人），放在那一則事件的時間；回覆、結論、審批、任務狀態照 task ID 與時間歸到卡片，
//   不讀自然語言猜。
// - 統籌收到的訊息前面 Tap-Code 接上的團隊說明與進展通知（[leaderPrompt]）：照 Tap-Code 自己寫的固定開頭拆開，不丟字。
// - 上傳的檔案引用照收件人改寫（[retargetUploads]）：工作樹成員讀不到專案根目錄的相對路徑，用絕對路徑。
import 'dart:collection' show Queue;
import 'dart:math' as math;

import '../api/models.dart' show Project, Session;
import '../cli/index.dart' show cliOf;
import 'paths.dart' show isAbsolutePath, isHomeRelativePath;
import 'session_list.dart' show visibleSessions;
import 'team.dart';
import 'team_notice_markdown.dart';
import 'transcript.dart' show CommandItem, Item, MessageOrigin, MessagePreface, MessageSection, UserItem, insertedAt;

export 'team_notice_markdown.dart';

/// 團隊有幾位成員「活跃」（團隊頁的「3/6」與側欄同一個口徑）：正在工作（含後台工作，後端的 `running`）或
/// 等你回應（`waiting_approval`）；休息中、待啟動、單純額度用完（`quota_exhausted`；後端在 CLI 還在忙時照舊寫 `running`）
/// 都不算。
int teamActiveCount(TeamSummary team) =>
    team.activeMembers.where((member) => member.isWorking && !member.isOnVacation).length;

/// 成員卡片是哪一種。
enum TeamWorkKind {
  /// 一個任務：從第一則帶這個 task ID 的事件開始（統籌的分派、你在右側欄的分派）。
  task,

  /// 你 @ 成員直接發的一則訊息（不經過統籌，統籌的對話紀錄裡沒有）。
  direct,

  /// 成員的回覆或審批找不到任務、也沒有更早的卡片時自成一張（後備）。
  member,
}

/// 統籌對話裡的一張成員卡片（`team_work_card.dart` 照它畫）。
class TeamWorkCard {
  TeamWorkCard._({
    required this.key,
    required this.kind,
    required this.at,
    required this.sessionId,
    this.taskId,
    this.task,
    this.anchor,
    this.taskCode,
    this.taskTitle,
  });

  /// 穩定的鍵：`task:<taskId>`、`msg:<seq>`、`work:<seq>`。
  final String key;
  final TeamWorkKind kind;

  /// 卡片放在對話的哪個時間（毫秒）：開卡那一則事件的時間。
  final int at;

  /// 這張卡是誰的：任務卡照任務此刻的負責人（轉派後換成新的成員），其他照事件的成員。
  final String sessionId;
  final String? taskId;

  /// 任務此刻的資料（任務已不在、還沒讀到時是 null）。
  final TeamTask? task;

  /// 開卡的那一則事件（分派、你的訊息、第一則回覆）。
  final TeamEvent? anchor;
  final String? taskCode;
  final String? taskTitle;

  /// 回覆與對不上回覆的結論，照時間排（[TeamBubbleEntry] 的 `conclusion` 是同一段文字的結論卡，帶改動檔案數）。
  final List<TeamBubbleEntry> replies = [];

  /// 卡片裡的紀錄：任務完成、暫停、取消、恢復、轉派、匯報、排隊的提示（全文）。
  final List<TeamEvent> log = [];

  /// 這張卡期間的審批（已處理的也在，卡片寫一行結果；沒處理的另外放在對話最下面）。
  final List<TeamEvent> approvals = [];

  bool _current = false;

  /// 這是那位成員目前的卡：成員此刻的狀態、正在執行的命令、上下文與額度只畫在這一張上（不把現在的狀態放到舊卡片上）。
  /// 任務卡照成員的 `taskId`；成員沒有任務時是他最近的一張卡。
  bool get current => _current;

  /// 還有沒處理的審批。
  bool get waitingApproval => approvals.any((event) => !event.approvalResolved);

  /// 最後一則回覆。
  TeamEvent? get latestReply => replies.lastOrNull?.event;

  /// 卡片裡最後一則內容的時間（回覆、紀錄、審批；沒有時是開卡的時間）。
  int get lastAt {
    var last = at;
    for (final event in [for (final entry in replies) entry.event, ...log, ...approvals]) {
      if (event.createdAt > last) last = event.createdAt;
    }
    return last;
  }
}

/// 「团队动态」分頁頂部的分組切換：
/// - [members]（預設）：成員卡片、直接訊息卡、成員的審批與驗證卡、已移出成員的卡片；
/// - [notices]：統籌收到的自動發送通知卡片（[LeaderRounds.team]），以及看守、恢復、系統等團隊層級事件；
/// - [all]：成員卡片與團隊通知混排。
enum TeamDynamicGroup { members, notices, all }

/// 判斷不屬於任何工作卡的零散事件（[TeamSessionLayout.loose]）歸入「成员」或「团队通知」分組（純函式，只照 `kind`、ID 與欄位，不讀自然語言）：
/// - `verify`（驗證卡）、`approval`（成員／已移出成員審批卡）→ [TeamDynamicGroup.members]；
/// - `user_msg` 若 `targetSessionId` 為非統籌成員（已移出成員的直接訊息）→ [TeamDynamicGroup.members]；
/// - `reply`、`member_update`、`dispatch`、`task_done`、`task_blocked`、`task_cancelled`、`task_progress`
///   若 `sessionId` 為非統籌成員（已移出成員的卡片）→ [TeamDynamicGroup.members]；
/// - `team_watchdog`（看守）、`recovery`（恢復）、`system`（團隊層級系統事件）與其餘分不出屬於誰的事件 → [TeamDynamicGroup.notices]。
TeamDynamicGroup teamLooseEventGroup(TeamEvent ev, TeamSummary summary) {
  switch (ev.kind) {
    case 'verify' || 'approval':
      return TeamDynamicGroup.members;
    case 'team_watchdog' || 'recovery' || 'system':
      return TeamDynamicGroup.notices;
    case 'user_msg':
      final target = ev.payload['targetSessionId'];
      if (target is String && target.isNotEmpty && !summary.isLeadershipSession(target)) {
        return TeamDynamicGroup.members;
      }
      return TeamDynamicGroup.notices;
    case 'reply' ||
        'member_update' ||
        'dispatch' ||
        'task_done' ||
        'task_blocked' ||
        'task_cancelled' ||
        'task_progress':
      final sid = ev.sessionId;
      if (sid != null && sid.isNotEmpty && !summary.isLeadershipSession(sid)) {
        return TeamDynamicGroup.members;
      }
      return TeamDynamicGroup.notices;
    default:
      return TeamDynamicGroup.notices;
  }
}

/// 判斷工作卡目前是否處於異常／待處理狀態。
bool teamWorkCardHasIssue(TeamWorkCard card, TeamSummary summary, {bool watchdogEnabled = false}) {
  if (card.waitingApproval) return true;
  final status = card.task?.status;
  if (status == 'blocked' || status == 'waiting_approval') return true;
  if (watchdogEnabled &&
      card.task != null &&
      status != 'done' &&
      status != 'cancelled' &&
      card.task!.attention != null) {
    return true;
  }
  final member = summary.memberBySession(card.sessionId);
  if (card.current && member != null && (member.isWaitingApproval || member.isBlocked || member.isQuotaExhausted)) {
    return true;
  }
  if (watchdogEnabled && card.current && member != null && !member.isOnVacation && member.attention != null) {
    return true;
  }
  return false;
}

/// 判斷工作卡目前是否正在進行中（含等待批准或異常）。
bool teamWorkCardIsActive(TeamWorkCard card, TeamSummary summary, {bool watchdogEnabled = false}) {
  if (teamWorkCardHasIssue(card, summary, watchdogEnabled: watchdogEnabled)) return true;
  final status = card.task?.status;
  if (status == 'running' || status == 'pending' || status == 'waiting_approval') return true;
  final member = summary.memberBySession(card.sessionId);
  return card.current && member != null && member.isWorking;
}

/// 判斷工作卡是否為已結束的歷史卡片（可採更緊湊的視覺收斂）。
bool teamWorkCardIsFinishedHistory(TeamWorkCard card, TeamSummary summary, {bool watchdogEnabled = false}) {
  if (card.current) return false;
  if (teamWorkCardHasIssue(card, summary, watchdogEnabled: watchdogEnabled)) return false;
  final status = card.task?.status;
  return status == 'done' || status == 'cancelled' || (card.kind != TeamWorkKind.task && card.replies.isNotEmpty);
}

/// 抽出「团队动态」頂部「当前进行中」即時槽要呈現的工作卡（依 [TeamWorkCard.lastAt] 由新到舊排序）。
List<TeamWorkCard> activeTeamWorkCards(
  TeamSessionLayout layout,
  TeamSummary summary, {
  bool watchdogEnabled = false,
  String? memberSessionId,
}) {
  final out = <TeamWorkCard>[
    for (final card in layout.cards)
      if ((memberSessionId == null || card.sessionId == memberSessionId) &&
          teamWorkCardIsActive(card, summary, watchdogEnabled: watchdogEnabled))
        card,
  ];
  out.sort((a, b) => b.lastAt.compareTo(a.lastAt));
  return out;
}

/// 依分組、「进行中与异常」開關與成員快篩過濾「团队动态」插入項目。
/// 「团队通知」分組不顯示成員卡片，且不套用成員快篩。
TeamSessionLayout filterTeamSessionLayout(
  TeamSessionLayout layout,
  TeamSummary summary, {
  required TeamDynamicGroup group,
  bool activeAndIssues = false,
  String? memberSessionId,
  bool watchdogEnabled = false,
}) {
  final effectiveMember = group == TeamDynamicGroup.notices ? null : memberSessionId;
  if (group == TeamDynamicGroup.all && !activeAndIssues && effectiveMember == null) return layout;
  final cards = group == TeamDynamicGroup.notices
      ? const <TeamWorkCard>[]
      : <TeamWorkCard>[
          for (final card in layout.cards)
            if ((effectiveMember == null || card.sessionId == effectiveMember) &&
                (!activeAndIssues || teamWorkCardIsActive(card, summary, watchdogEnabled: watchdogEnabled)))
              card,
        ];
  final loose = <TeamEvent>[
    for (final ev in layout.loose)
      if (_matchLooseEvent(
        ev,
        summary: summary,
        group: group,
        activeAndIssues: activeAndIssues,
        memberSessionId: effectiveMember,
        watchdogEnabled: watchdogEnabled,
      ))
        ev,
  ];
  return (cards: cards, loose: loose);
}

bool _matchLooseEvent(
  TeamEvent ev, {
  required TeamSummary summary,
  required TeamDynamicGroup group,
  required bool activeAndIssues,
  String? memberSessionId,
  required bool watchdogEnabled,
}) {
  if (group != TeamDynamicGroup.all && teamLooseEventGroup(ev, summary) != group) {
    return false;
  }
  if (memberSessionId != null) {
    final targetSid = ev.payload['targetSessionId'] as String?;
    final matchedMember =
        ev.sessionId == memberSessionId ||
        targetSid == memberSessionId ||
        (ev.kind == 'verify' && ev.verifyJob.requesters.contains(memberSessionId));
    if (!matchedMember) return false;
  }
  if (activeAndIssues) {
    if (ev.kind == 'verify') {
      final job = ev.verifyJob;
      return job.active || job.failed || job.status == 'interrupted';
    }
    if (ev.kind == 'approval') return !ev.approvalResolved;
    if (watchdogEnabled && ev.isWatchdog) return !ev.watchdogResolved;
    return ev.kind == 'task_blocked' || ev.kind == 'recovery';
  }
  return true;
}

const _issueNoticeEntryKinds = {'blocked', 'ended', 'denied', 'deleted', 'quota_exhausted', 'wake_delayed'};

/// 判斷統籌收到的通知卡片（[LeaderRounds.team] 裡的 [UserItem]）是否屬「进行中与异常」（純函式）。
/// 依後端結構化 `origin.kind`、配對事件 `payload` 與 [LeaderPrompt]／[TeamNoticeItem] 種類判定；
/// 傳入 `includeActive: false` 時僅判斷緊急異常（排除進行中／排隊中的驗證通知），供琥珀色未讀角標使用。
bool teamNoticeRoundHasIssueOrActive(
  UserItem item, {
  TeamEvent? event,
  LeaderPrompt? prompt,
  bool includeActive = true,
}) {
  final originKind = item.origin?.kind;
  if (originKind == 'watchdog' || originKind == 'resource') return true;
  if (event?.payload['watchdog'] == true) return true;
  final resolvedPrompt = prompt ?? leaderPrompt(item.text, origin: item.origin, hasImages: (item.images ?? 0) > 0);
  if (resolvedPrompt.watchdog || resolvedPrompt.resource) return true;
  if (originKind == 'verify' || event?.isDirectVerification == true || resolvedPrompt.verify != null) {
    final rawStatus = (event?.payload['status'] as String?) ?? resolvedPrompt.verify?.status ?? '';
    if (rawStatus == 'failed' || rawStatus == 'interrupted' || rawStatus == '失败' || rawStatus == '已中断') {
      return true;
    }
    return includeActive && (rawStatus == 'running' || rawStatus == 'queued');
  }
  final rawEntries = event?.payload['entries'];
  if (rawEntries is List && rawEntries.isNotEmpty) {
    final maps = [
      for (final entry in rawEntries)
        if (entry is Map) entry,
    ];
    for (final entry in maps) {
      final kind = entry['kind'] as String?;
      if (kind != null && _issueNoticeEntryKinds.contains(kind)) return true;
    }
    if (maps.any((entry) => entry['kind'] == 'verify')) {
      final items = teamNoticeItems(resolvedPrompt.preface ?? item.text, entries: maps);
      return items.any(
        (entry) => entry.kind == 'verify' && (entry.tone == TeamNoticeTone.failed || entry.result == '验证已中断'),
      );
    }
    return false;
  }
  final text = resolvedPrompt.preface ?? item.text;
  final parsed = teamNoticeItems(text);
  return parsed.any((entry) => entry.tone == TeamNoticeTone.failed || entry.result == '验证已中断');
}

/// 判斷統籌收到的通知卡片是否屬緊急未讀（只含失敗、中斷、受阻、看守、資源等異常，不含進行中或排隊中的驗證）。
bool teamNoticeRoundIsUrgent(UserItem item, {TeamEvent? event, LeaderPrompt? prompt}) =>
    teamNoticeRoundHasIssueOrActive(item, event: event, prompt: prompt, includeActive: false);

/// 「团队动态」兩組（「成员」「团队通知」）各自的未讀數、緊急標記與更新後的已讀水位。
class TeamDynamicUnread {
  const TeamDynamicUnread({
    required this.members,
    required this.notices,
    required this.membersUrgent,
    required this.noticesUrgent,
    required this.seenMembersAt,
    required this.seenNoticesAt,
  });

  static const zero = TeamDynamicUnread(
    members: 0,
    notices: 0,
    membersUrgent: false,
    noticesUrgent: false,
    seenMembersAt: null,
    seenNoticesAt: null,
  );

  final int members;
  final int notices;
  final bool membersUrgent;
  final bool noticesUrgent;
  final int? seenMembersAt;
  final int? seenNoticesAt;

  /// 「团队动态」分頁標籤旁顯示的總未讀數（兩組合計）。
  int get total => members + notices;

  /// 任一組含緊急未讀時，「团队动态」分頁未讀角標使用琥珀色。
  bool get anyUrgent => membersUrgent || noticesUrgent;
}

/// 計算「团队动态」兩組（「成员」「团队通知」）各自的未讀數、緊急琥珀色與最新已讀水位（純函式）：
/// - 首次載入（[seenMembersAt]／[seenNoticesAt] 為 null）記錄當前最新時間，已存在的項目不計未讀；
/// - 停留在「团队动态」分頁時，查看「成员」只清成員組未讀、查看「团队通知」只清通知組未讀、查看「全部」兩組皆清；
/// - 歸組依 [teamLooseEventGroup]：成員卡片、成員零散事件（驗證、審批、已移出成員）與掛在任務卡上的看守異常歸「成员」；
///   通知卡片（[noticeTimes]）、看守／恢復／系統與無法歸屬的事件、無任務卡的看守異常與統籌暫時無法接收通知歸「团队通知」；
/// - 緊急琥珀色按組各自決定，並合併供「团队动态」分頁標籤使用。
TeamDynamicUnread computeTeamDynamicUnread({
  required TeamSessionLayout layout,
  required TeamSummary summary,
  required List<TeamEvent> allEvents,
  required Map<String, TeamTask> tasks,
  required List<int> noticeTimes,
  List<int> urgentNoticeTimes = const [],
  required bool watchdogEnabled,
  required LeaderTab activeTab,
  required TeamDynamicGroup activeGroup,
  required int? seenMembersAt,
  required int? seenNoticesAt,
  bool hasMemberPending = false,
  bool hasNoticePending = false,
}) {
  final memberTimes = <int>[for (final card in layout.cards) card.at];
  final memberUrgentTimes = <int>[
    for (final card in layout.cards)
      if (teamWorkCardHasIssue(card, summary, watchdogEnabled: watchdogEnabled)) card.lastAt,
  ];
  final noticeGroupTimes = <int>[...noticeTimes];
  final noticeUrgentTimes = <int>[...urgentNoticeTimes];

  for (final event in layout.loose) {
    final group = teamLooseEventGroup(event, summary);
    if (group == TeamDynamicGroup.members) {
      memberTimes.add(event.createdAt);
      if ((event.kind == 'verify' && (event.verifyJob.failed || event.verifyJob.status == 'interrupted')) ||
          (event.kind == 'approval' && !event.approvalResolved) ||
          event.kind == 'task_blocked') {
        memberUrgentTimes.add(event.createdAt);
      }
    } else {
      noticeGroupTimes.add(event.createdAt);
      if ((watchdogEnabled && event.isWatchdog && !event.watchdogResolved) ||
          event.kind == 'task_blocked' ||
          event.kind == 'recovery') {
        noticeUrgentTimes.add(event.createdAt);
      }
    }
  }

  if (watchdogEnabled) {
    final looseIncidents = <String>{
      for (final ev in layout.loose)
        if (ev.isWatchdog && ev.incidentId != null) ev.incidentId!,
    };
    final cardTaskIds = <String>{
      for (final card in layout.cards)
        if (card.taskId != null && card.taskId!.isNotEmpty) card.taskId!,
    };
    final openedAtByIncident = <String, int>{};
    for (final ev in allEvents) {
      if (!ev.isWatchdog) continue;
      final id = ev.incidentId;
      if (id == null || id.isEmpty) continue;
      if (ev.watchdogChange == 'opened') {
        openedAtByIncident[id] = ev.createdAt;
      } else {
        openedAtByIncident.putIfAbsent(id, () => ev.createdAt);
      }
    }
    for (final att in unresolvedWatchdogAttentions(allEvents, tasks, watchdogEnabled: true)) {
      if (att.id.isNotEmpty && looseIncidents.contains(att.id)) continue;
      final openedAt = (att.id.isNotEmpty ? openedAtByIncident[att.id] : null) ?? att.since;
      if (openedAt <= 0) continue;
      if (att.taskId.isNotEmpty && cardTaskIds.contains(att.taskId)) {
        memberTimes.add(openedAt);
        memberUrgentTimes.add(openedAt);
      } else {
        noticeGroupTimes.add(openedAt);
        noticeUrgentTimes.add(openedAt);
      }
    }
    if (summary.watchdog?.isLeaderUnavailable == true) {
      final blockedAt = summary.watchdog!.oldestPendingAt;
      if (blockedAt != null && blockedAt > 0) {
        noticeGroupTimes.add(blockedAt);
        noticeUrgentTimes.add(blockedAt);
      }
    }
  }

  final initialHighWater = math.max(memberTimes.fold<int>(0, math.max), noticeGroupTimes.fold<int>(0, math.max));
  final inTeam = activeTab == LeaderTab.team;
  final clearMembers = seenMembersAt == null || (inTeam && activeGroup != TeamDynamicGroup.notices);
  final clearNotices = seenNoticesAt == null || (inTeam && activeGroup != TeamDynamicGroup.members);

  final nextSeenMembers = seenMembersAt == null
      ? initialHighWater
      : clearMembers
      ? memberTimes.fold<int>(seenMembersAt, math.max)
      : seenMembersAt;
  final nextSeenNotices = seenNoticesAt == null
      ? initialHighWater
      : clearNotices
      ? noticeGroupTimes.fold<int>(seenNoticesAt, math.max)
      : seenNoticesAt;

  final membersCount = clearMembers ? 0 : memberTimes.where((at) => at > nextSeenMembers).length;
  final noticesCount = clearNotices ? 0 : noticeGroupTimes.where((at) => at > nextSeenNotices).length;

  final membersUrgent = membersCount > 0 && (hasMemberPending || memberUrgentTimes.any((at) => at > nextSeenMembers));
  final noticesUrgent = noticesCount > 0 && (hasNoticePending || noticeUrgentTimes.any((at) => at > nextSeenNotices));

  return TeamDynamicUnread(
    members: membersCount,
    notices: noticesCount,
    membersUrgent: membersUrgent,
    noticesUrgent: noticesUrgent,
    seenMembersAt: nextSeenMembers,
    seenNoticesAt: nextSeenNotices,
  );
}

/// [teamSessionLayout] 的結果：成員卡片，與不屬於任何卡片、要照時間另外插入的事件（系統提示、驗證、已移出成員的卡片…）。
typedef TeamSessionLayout = ({List<TeamWorkCard> cards, List<TeamEvent> loose});

/// 團隊事件排成成員卡片（純函式，照事件的 kind、ID 與時間，不讀自然語言）：
/// - 任務卡：第一則帶這個 `taskId` 的事件開卡（統籌的 `dispatch`、你分派的 `member_update`；往前翻還沒讀到分派時是讀到的
///   第一則）。之後帶同一個 `taskId` 的回覆、結論、審批、任務狀態都放進這張卡。負責人照任務此刻的資料。
/// - 直接訊息卡：`user_msg` 的收件人不是統籌。
/// - 沒有 `taskId` 的回覆、審批、成員名下的系統提示：放進那位成員在這則事件之前最近的一張卡；沒有時自成一張。
/// - 不放進卡片：統籌自己的回覆與結論、給統籌的訊息（統籌的對話紀錄裡本來就有）、自動通知統籌的提示（統籌紀錄裡有那則
///   通知，見 [leaderPrompt]）。
TeamSessionLayout teamSessionLayout(
  List<TeamEvent> events,
  Map<String, TeamTask> tasks,
  TeamSummary summary, {
  bool watchdogEnabled = false,
  String? screenSessionId,
}) {
  final dedupedEvents = latestTaskProgressOnly(events);
  final sourceEvents = watchdogEnabled
      ? latestWatchdogOnly(dedupedEvents)
      : [
          for (final event in dedupedEvents)
            if (!event.isWatchdog) event,
        ];
  final cards = <TeamWorkCard>[];
  final byTask = <String, TeamWorkCard>{};
  final loose = <TeamEvent>[];
  // 僅排除畫面上正在顯示的那一個統籌會話（其審批與回覆由會話頁本身畫出）；交接期間畫面外另一席的審批與回覆照一般成員卡呈現。
  final screenSid = (screenSessionId != null && screenSessionId.isNotEmpty)
      ? screenSessionId
      : summary.connectedLeaderMember?.sessionId;
  bool isScreenLeader(String? sid) => sid != null && sid == screenSid;
  bool isLeaderSid(String? sid) => summary.isLeadershipSession(sid);
  bool member(String? sid) => sid != null && !isScreenLeader(sid) && summary.memberBySession(sid) != null;
  final replyKeys = <String>{
    for (final event in sourceEvents)
      if (event.isReply && event.replyKey != null) '${event.sessionId}\u0000${event.replyKey}',
  };
  final conclusionOf = <String, TeamEvent>{
    for (final event in sourceEvents)
      if (event.isConclusion && event.replyKey != null) '${event.sessionId}\u0000${event.replyKey}': event,
  };

  /// 那位成員在 [at] 之前最近的一張卡。
  TeamWorkCard? latestOf(String sid, int at) {
    for (var i = cards.length - 1; i >= 0; i--) {
      final card = cards[i];
      if (card.sessionId == sid && card.at <= at) return card;
    }
    return null;
  }

  /// 照 task ID、再照成員最近的一張卡；都沒有時開一張後備卡。
  TeamWorkCard place(TeamEvent event) {
    final sid = event.sessionId!;
    final byId = event.taskId == null ? null : byTask[event.taskId];
    if (byId != null) return byId;
    final latest = latestOf(sid, event.createdAt);
    if (latest != null) return latest;
    final card = TeamWorkCard._(
      key: 'work:${event.seq}',
      kind: TeamWorkKind.member,
      at: event.createdAt,
      sessionId: sid,
      anchor: event,
    );
    cards.add(card);
    return card;
  }

  for (final event in sourceEvents) {
    final sid = event.sessionId;
    final taskId = event.taskId;
    var opened = false;
    // 任務：第一則帶這個 task ID 的事件開卡。負責人是統籌自己的任務不開卡（統籌的工作在它的對話裡）。
    if (taskId != null && !byTask.containsKey(taskId) && event.kind != 'verify') {
      final task = tasks[taskId];
      final assignment = _assignment(event);
      final owner =
          task?.assigneeSessionId ??
          assignment?.sessionId ??
          ((event.kind == 'dispatch' || (event.kind == 'member_update' && !event.isConclusion)) ? null : sid);
      if (owner != null && !isLeaderSid(owner)) {
        final card = TeamWorkCard._(
          key: 'task:$taskId',
          kind: TeamWorkKind.task,
          at: event.createdAt,
          sessionId: owner,
          taskId: taskId,
          task: task,
          anchor: event,
          taskCode: task?.code ?? event.taskCode ?? assignment?.code,
          taskTitle: task?.title ?? event.taskTitle ?? assignment?.title,
        );
        cards.add(card);
        byTask[taskId] = card;
        opened = event.kind == 'dispatch' || (event.kind == 'member_update' && !event.isConclusion);
      }
    }
    if (opened) continue;
    switch (event.kind) {
      case 'user_msg':
        final target = event.payload['targetSessionId'];
        if (target is String && member(target)) {
          cards.add(
            TeamWorkCard._(
              key: 'msg:${event.seq}',
              kind: TeamWorkKind.direct,
              at: event.createdAt,
              sessionId: target,
              anchor: event,
            ),
          );
        } else if (target is String && !isLeaderSid(target)) {
          // 收件人已不在團隊裡：照原本的小卡另外插入。
          loose.add(event);
        }
      case 'reply' || 'member_update' when event.isReply || event.isConclusion:
        if (isScreenLeader(sid)) continue;
        if (!member(sid)) {
          loose.add(event);
          continue;
        }
        final key = event.replyKey;
        if (event.isConclusion && key != null && replyKeys.contains('$sid\u0000$key')) continue;
        place(event).replies
            .add((event: event, conclusion: event.isReply && key != null ? conclusionOf['$sid\u0000$key'] : null));
      case 'approval':
        if (isScreenLeader(sid)) continue;
        if (!member(sid)) {
          loose.add(event);
          continue;
        }
        place(event).approvals.add(event);
      case 'system' when event.isLeaderNotice || event.isDirectVerification:
        continue;
      case 'verify':
        loose.add(event);
      default:
        final card = taskId != null ? byTask[taskId] : (member(sid) ? latestOf(sid!, event.createdAt) : null);
        if (card != null) {
          card.log.add(event);
        } else {
          loose.add(event);
        }
    }
  }

  // 成員目前的卡：任務卡照成員的 taskId；沒有任務時是他最近的一張卡。
  for (final m in summary.members) {
    if (isScreenLeader(m.sessionId)) continue;
    final mine = [
      for (final card in cards)
        if (card.sessionId == m.sessionId) card,
    ];
    if (mine.isEmpty) continue;
    final current = m.taskId != null ? mine.where((card) => card.taskId == m.taskId).lastOrNull : mine.last;
    current?._current = true;
  }
  return (cards: cards, loose: latestVerifyOnly(loose));
}

/// 成員卡片（[teamSessionLayout] 的 `cards`）。
List<TeamWorkCard> teamWorkCards(
  List<TeamEvent> events,
  Map<String, TeamTask> tasks,
  TeamSummary summary, {
  bool watchdogEnabled = false,
  String? screenSessionId,
}) =>
    teamSessionLayout(events, tasks, summary, watchdogEnabled: watchdogEnabled, screenSessionId: screenSessionId).cards;

/// 分派事件裡的第一項（`payload.assignments`）。
({String? code, String? title, String? sessionId})? _assignment(TeamEvent event) {
  final list = event.payload['assignments'];
  if (list is! List || list.isEmpty || list.first is! Map) return null;
  final raw = list.first as Map;
  String? text(Object? value) => value is String && value.isNotEmpty ? value : null;
  return (code: text(raw['code']), title: text(raw['title']), sessionId: text(raw['sessionId']));
}

/// 卡片上的時間：任務送達到結束（或現在）是「用时」；後端還沒給送達時間時照實寫分派與結束的時刻，不估用時。
/// [now] 是現在（毫秒），[today] 給測試固定今天（時刻是今天的只寫「12:34」）。
String? teamWorkTimeText(TeamWorkCard card, {required int now, DateTime? today}) {
  final task = card.task;
  if (card.kind != TeamWorkKind.task || task == null) return null;
  final finished = const {'done', 'cancelled'}.contains(task.status);
  final end = task.finishedAt ?? task.updatedAt;
  final delivered = task.deliveredAt;
  if (delivered != null && delivered > 0) {
    return '用时 ${verifyDurationText(math.max(0, (finished ? end : now) - delivered))}';
  }
  final start = '分派于 ${verifyTimeText(task.createdAt, now: today)}';
  if (!finished) return start;
  return '$start · ${task.status == 'done' ? '完成' : '取消'}于 ${verifyTimeText(end, now: today)}';
}

// ── 統籌收到的訊息 ──

/// 自動發送內容的固定開頭：
/// 舊版帶「【Tap-Code …】」，新版改為不帶產品名的「【…】」；開啟語言轉換時可能轉為繁體，
/// 退回文字辨識時一律經 [FoldedTeamText] 折疊後同時比對新舊兩套標頭。
const teamNoticeHead = '【Tap-Code 团队通知】';
const teamBriefingHead = '【Tap-Code 团队说明】';
const teamRulesHead = '【Tap-Code 团队规则】';
const teamRulesUpdatedHead = '【Tap-Code 团队规则已更新】';
const teamRoleHead = '【Tap-Code 角色说明】';
const teamRoleUpdatedHead = '【Tap-Code 角色说明已更新】';
const teamResourceHead = '【Tap-Code 资源】';
const teamPrivateReviewHead = '【Tap-Code 私人工作评价】';
const teamVerifyHead = '【Tap-Code 验证结果】';
const teamWatchdogHead = '【Tap-Code 团队看守】';
const teamContinuedHead = '【Tap-Code 附加内容（续）】';

const teamPlainNoticeHead = '【团队通知】';
const teamPlainBriefingHead = '【团队说明】';
const teamPlainRulesHead = '【团队规则】';
const teamPlainRulesUpdatedHead = '【团队规则已更新】';
const teamPlainRoleHead = '【角色说明】';
const teamPlainRoleUpdatedHead = '【角色说明已更新】';
const teamPlainResourceHead = '【资源提醒】';
const teamPlainPrivateReviewHead = '【私人工作评价】';
const teamPlainVerifyHead = '【验证结果】';
const teamPlainWatchdogHead = '【团队看守】';
const teamPlainContinuedHead = '【附加内容（续）】';

const teamUserLine = '以下是用户的消息：';
const teamMemberLine = '以下是本次的消息：';

/// 舊版帶產品名前綴（無 `origin` 時退回辨識舊紀錄用）。
const teamHeadPrefix = '【Tap-Code ';

/// 統籌休假與銷假系統自動送出的交接包首行開頭（對照後端 `server/src/teams/handoff.rs`）。
const teamHandoffHead = '[团队交接包 | ';

const _headerDefs = <({String kind, List<String> heads})>[
  (kind: 'notice', heads: [teamNoticeHead, teamPlainNoticeHead]),
  (kind: 'briefing', heads: [teamBriefingHead, teamPlainBriefingHead]),
  (kind: 'rules_update', heads: [teamRulesUpdatedHead, teamPlainRulesUpdatedHead]),
  (kind: 'rules', heads: [teamRulesHead, teamPlainRulesHead]),
  (kind: 'role_update', heads: [teamRoleUpdatedHead, teamPlainRoleUpdatedHead]),
  (kind: 'role', heads: [teamRoleHead, teamPlainRoleHead]),
  (kind: 'verify', heads: [teamVerifyHead, teamPlainVerifyHead]),
  (kind: 'watchdog', heads: [teamWatchdogHead, teamPlainWatchdogHead]),
  (kind: 'resource', heads: [teamResourceHead, teamPlainResourceHead]),
  (kind: 'continued', heads: [teamContinuedHead, teamPlainContinuedHead]),
  (kind: 'private_review', heads: [teamPrivateReviewHead, teamPlainPrivateReviewHead]),
];

/// 可在通知卡片與氣泡附帶說明裡預設收起、點擊展開該段內容的段落種類。
const teamExpandableSectionKinds = {'briefing', 'rules', 'rules_update', 'role', 'role_update', 'continued'};

/// 一則自動發送訊息拆出的一段內容：有 `origin.sections` 時直接按 UTF-16 範圍切片，否則退回標頭位置拆段。
class TeamPromptSection {
  const TeamPromptSection({required this.kind, required this.text});

  /// 段落種類（`briefing`、`rules`、`rules_update`、`role`、`role_update`、
  /// `notice`、`verify`、`watchdog`、`resource`、`continued`、`private_review`、`handoff`、`dispatch`）。
  final String kind;

  /// 該段的原文（已去除前後空行與分隔提示行）。
  final String text;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is TeamPromptSection && kind == other.kind && text == other.text;

  @override
  int get hashCode => Object.hash(kind, text);
}

final _leadingBracketHeader = RegExp(r'^\s*【[^】\r\n]+】[ \t]*(?:\r?\n)?');

/// 剝除段落開頭的 `【…】` 標頭供展開內容顯示（若整段僅有標頭則保留原文）。
String stripTeamSectionHeader(String raw) {
  final stripped = raw.replaceFirst(_leadingBracketHeader, '').trim();
  return stripped.isEmpty ? raw.trim() : stripped;
}

bool _startsWithHandoffHead(String text) =>
    foldTeamZh(text.substring(0, math.min(text.length, 24))).startsWith(teamHandoffHead);

/// 舊版直接送達的驗證結果開頭（供舊紀錄相容）。
final _legacyDirectVerify = RegExp(r'^\[验证结果\]\s+(.+?) · (通过|失败|已中断)(?: · (用时 \d+ 分钟))?(?:\r?\n|$)');

/// 統籌收到的一則訊息是哪一種。
enum LeaderPromptKind {
  /// 你的訊息，前面沒有接東西。
  plain,

  /// 只有進展通知（統籌閒著時後端另開一輪送的；可能接著角色說明的更新）。
  notice,

  /// 只有團隊說明或角色說明、沒有你的字（說明太長時拆成幾則送出的前面幾則）。
  preface,

  /// Tap-Code 接上的段落，接著你的訊息。
  withPreface,

  /// Tap-Code 自動發送的統籌交接包（`[团队交接包 | ...]`）。
  handoff,
}

/// 系統交接包首行解析出的結構化摘要資訊。
typedef TeamHandoffMeta = ({String? direction, String? segment, String? revision, String? termId});

/// 解析 `[团队交接包 | 团队：... | 任期：... | 方向：去程（休假交接） (outbound) | 版本：r1 | ... | 分段：1/2]` 首行（繁簡一致）。
TeamHandoffMeta? parseTeamHandoffHeader(String text) {
  final folded = FoldedTeamText(text);
  final start = folded.text.indexOf(teamHandoffHead);
  if (start < 0) return null;
  final lineEnd = folded.text.indexOf('\n', start);
  final foldedFirst = (lineEnd < 0 ? folded.text.substring(start) : folded.text.substring(start, lineEnd)).trim();
  final originFirst = (lineEnd < 0 ? folded.sliceOrigin(start) : folded.sliceOrigin(start, lineEnd)).trim();
  final headLen = teamHandoffHead.length;
  final close = foldedFirst.indexOf(']');
  final innerFolded = close > headLen ? foldedFirst.substring(headLen, close) : foldedFirst.substring(headLen);
  final originClose = originFirst.indexOf(']');
  final originHeadLen = folded.originIndex(start + headLen) - folded.originIndex(start);
  final innerOrigin = originClose > originHeadLen
      ? originFirst.substring(originHeadLen, originClose)
      : originFirst.substring(originHeadLen);
  final foldedParts = innerFolded.split('|');
  final originParts = innerOrigin.split('|');
  String? direction;
  String? segment;
  String? revision;
  String? termId;
  for (var i = 0; i < foldedParts.length; i++) {
    final part = foldedParts[i].trim();
    final orig = i < originParts.length ? originParts[i].trim() : part;
    if (part.startsWith('方向：')) {
      final rawDir = part.substring('方向：'.length).trim();
      final cleanedFolded = rawDir.replaceFirst(RegExp(r'\s*\((?:outbound|inbound)\)\s*$'), '').trim();
      if (rawDir.contains('(outbound)') || cleanedFolded == 'outbound' || cleanedFolded == '去程（休假交接）') {
        direction = '去程（休假交接）';
      } else if (rawDir.contains('(inbound)') || cleanedFolded == 'inbound' || cleanedFolded == '回程（销假归还）') {
        direction = '回程（销假归还）';
      } else {
        final origDir = orig.startsWith('方向：') ? orig.substring('方向：'.length).trim() : orig;
        final cleanedOrig = origDir.replaceFirst(RegExp(r'\s*\((?:outbound|inbound)\)\s*$'), '').trim();
        if (cleanedOrig.isNotEmpty) direction = cleanedOrig;
      }
    } else if (part.startsWith('分段：')) {
      final rawSeg = orig.startsWith('分段：') ? orig.substring('分段：'.length).trim() : part.substring('分段：'.length).trim();
      if (rawSeg.isNotEmpty) segment = rawSeg;
    } else if (part.startsWith('版本：')) {
      final rawRev = orig.startsWith('版本：') ? orig.substring('版本：'.length).trim() : part.substring('版本：'.length).trim();
      if (rawRev.isNotEmpty) revision = rawRev;
    } else if (part.startsWith('任期：')) {
      final rawTerm = orig.startsWith('任期：')
          ? orig.substring('任期：'.length).trim()
          : part.substring('任期：'.length).trim();
      if (rawTerm.isNotEmpty) termId = rawTerm;
    }
  }
  return (direction: direction, segment: segment, revision: revision, termId: termId);
}

/// 依交接包首行建構 [TeamNoticeCard] 的摘要列，使原文預設收合、點擊「原文」後以 Markdown 渲染全文。
TeamNoticeItem teamHandoffNoticeItem(String text) {
  final meta = parseTeamHandoffHeader(text);
  final direction = meta?.direction;
  final segment = meta?.segment;
  final revision = meta?.revision;
  final result = (direction != null && direction.isNotEmpty) ? direction : '团队交接包';
  final detail = (segment != null && segment.isNotEmpty)
      ? '分段 $segment'
      : (revision != null && revision.isNotEmpty ? '版本 $revision' : null);
  return TeamNoticeItem(kind: 'handoff', result: result, detail: detail, tone: TeamNoticeTone.info);
}

class LeaderPrompt {
  const LeaderPrompt({
    required this.kind,
    required this.body,
    this.preface,
    this.sections = const [],
    this.briefing = false,
    this.rules = false,
    this.rulesUpdated = false,
    this.role = false,
    this.roleUpdated = false,
    this.resource = false,
    this.privateReview = false,
    this.notices = 0,
    this.notice = false,
    this.watchdog = false,
    this.watchdogs = 0,
    this.verify,
    this.review = 0,
    this.reviewRequest = false,
    this.continued = false,
    this.handoff,
  });

  final LeaderPromptKind kind;

  /// 你打的字（[LeaderPromptKind.notice]、[LeaderPromptKind.preface] 時是空的）。
  final String body;

  /// 自動接上的那一段原文（含分隔的那一行）；[LeaderPromptKind.plain] 時是 null。
  final String? preface;

  /// 依 `origin.sections`（或退回標頭規則）拆出的自動發送段落列表；無拆段時為空。
  final List<TeamPromptSection> sections;

  /// 有團隊說明、團隊規則、角色說明、資源提醒、私人評價、進展通知、看守通知。
  final bool briefing;
  final bool rules;
  final bool rulesUpdated;
  final bool role;
  final bool roleUpdated;
  final bool resource;
  final bool privateReview;
  final bool notice;
  final bool watchdog;

  /// 通知裡有幾條成員進展（「1. …」「2. …」）。
  final int notices;

  /// 看守通知裡有幾項需要關注的任務。
  final int watchdogs;

  /// 驗證結果（「【Tap-Code 验证结果】后端测试 · 通过 · 用时 4 分钟」）：名稱與結果；不是時是 null。
  final ({String name, String status})? verify;

  /// 評價請求（「用户请求评价成员」）請統籌評價幾位成員；不是時是 0。
  final int review;

  /// 這則是否為使用者請求評價成員的通知（含續段）。
  final bool reviewRequest;

  /// 附加內容拆開後的續段（「（续）」）。
  final bool continued;

  /// 系統交接包的解析摘要（僅 [LeaderPromptKind.handoff] 時有值）。
  final TeamHandoffMeta? handoff;

  /// 有通知事件時，條數照事件的 `entries`：原文拆出的行數可能比實際多（角色說明的內容、結論裡的編號）。
  LeaderPrompt withNotices(int count) => LeaderPrompt(
    kind: kind,
    body: body,
    preface: preface,
    sections: sections,
    briefing: briefing,
    rules: rules,
    rulesUpdated: rulesUpdated,
    role: role,
    roleUpdated: roleUpdated,
    resource: resource,
    privateReview: privateReview,
    notices: count,
    notice: notice,
    watchdog: watchdog,
    watchdogs: watchdogs,
    verify: verify,
    review: review,
    reviewRequest: reviewRequest,
    continued: continued,
    handoff: handoff,
  );

  /// 有看守通知事件時，關注項數照事件的 `entries`。
  LeaderPrompt withWatchdogs(int count) => LeaderPrompt(
    kind: kind,
    body: body,
    preface: preface,
    sections: sections,
    briefing: briefing,
    rules: rules,
    rulesUpdated: rulesUpdated,
    role: role,
    roleUpdated: roleUpdated,
    resource: resource,
    privateReview: privateReview,
    notices: notices,
    notice: notice,
    watchdog: watchdog,
    watchdogs: count,
    verify: verify,
    review: review,
    reviewRequest: reviewRequest,
    continued: continued,
    handoff: handoff,
  );

  /// 接上了哪些（照順序：團隊說明、團隊規則、角色說明、資源提醒、私人評價、成員進展、看守提醒）。
  List<String> get _parts => [
    if (briefing) '团队说明',
    if (rulesUpdated) '团队规则更新' else if (rules) '团队规则',
    if (roleUpdated) '角色说明更新' else if (role) '角色说明',
    if (resource) '资源提醒',
    if (privateReview) '私人工作评价',
    if (notices > 0) '$notices 条成员进展' else if (notice && kind != LeaderPromptKind.notice) '团队通知',
    if (watchdogs > 0) '$watchdogs 项任务需关注' else if (watchdog && kind != LeaderPromptKind.notice) '团队看守',
  ];

  /// 整則系統訊息卡片的標頭標題（例如「角色说明已更新」「团队规则已更新」「资源提醒」「验证结果」「附加内容（续）」）。
  String get standaloneTitle {
    if (kind == LeaderPromptKind.plain) return '';
    if (kind == LeaderPromptKind.handoff) return '团队交接包';
    if (verify != null) return '验证结果';
    if (reviewRequest) return continued ? '评价请求（续）' : '评价请求';
    if (kind == LeaderPromptKind.notice) {
      if (watchdog && !notice) return '团队看守';
      if (notice) return '团队通知';
    }
    if (continued) return '附加内容（续）';
    final titles = [
      if (briefing) '团队说明',
      if (rulesUpdated) '团队规则已更新' else if (rules) '团队规则',
      if (roleUpdated) '角色说明已更新' else if (role) '角色说明',
      if (resource) '资源提醒',
      if (privateReview) '私人工作评价',
    ];
    if (titles.isNotEmpty) return _joined(titles);
    final raw = preface;
    if (raw != null) {
      if (raw.startsWith(teamHeadPrefix)) {
        final end = raw.indexOf('】', teamHeadPrefix.length);
        if (end > teamHeadPrefix.length) {
          final title = raw.substring(teamHeadPrefix.length, end).trim();
          if (title.isNotEmpty) return title;
        }
      } else if (raw.startsWith('【')) {
        final end = raw.indexOf('】', 1);
        if (end > 1) {
          final title = raw.substring(1, end).trim();
          if (title.isNotEmpty) return title;
        }
      }
    }
    return '附带说明';
  }

  /// 那一段的小標（簡體中文，介面用）：「附带角色说明更新」「附带角色说明与 2 条成员进展」；只有通知的那一則寫「团队通知 · 2 条成员
  /// 进展」，接著角色說明時後面註明。
  String get label {
    if (kind == LeaderPromptKind.plain) return '';
    if (kind == LeaderPromptKind.handoff) {
      final seg = handoff?.segment;
      return (seg != null && seg.isNotEmpty) ? '团队交接包（$seg）' : '团队交接包';
    }
    if (verify case final verify?) {
      return ['验证结果', verify.name, verify.status].where((part) => part.isNotEmpty).join(' · ');
    }
    if (review > 0) return '评价请求 · $review 位成员${continued ? '（续）' : ''}';
    if (reviewRequest) return continued ? '评价请求（续）' : '评价请求';
    final parts = _parts;
    if (kind == LeaderPromptKind.notice) {
      if (watchdog && !notice) {
        final extra = parts.where((part) => !part.endsWith('项任务需关注')).toList();
        return [
          '团队看守',
          if (watchdogs > 0) '$watchdogs 项任务需关注',
          if (extra.isNotEmpty) _glue('附带', _joined(extra)),
        ].join(' · ');
      }
      final extra = parts.where((part) => !part.endsWith('条成员进展')).toList();
      return ['团队通知', if (notices > 0) '$notices 条成员进展', if (extra.isNotEmpty) _glue('附带', _joined(extra))].join(' · ');
    }
    if (parts.isEmpty) return continued ? '附带内容（续）' : '附带团队通知';
    return _glue('附带', _joined(parts)) + (continued ? '（续）' : '');
  }
}

/// 「甲」「甲与乙」「甲、乙与丙」。
String _joined(List<String> parts) =>
    parts.length == 1 ? parts.single : _glue('${parts.sublist(0, parts.length - 1).join('、')}与', parts.last);

/// 接在中文後面的數字前面空一格（「附带 2 条成员进展」）。
String _glue(String before, String part) => RegExp(r'^\d').hasMatch(part) ? '$before $part' : '$before$part';

final _teamSpaces = RegExp(r'\s+');

/// 壓縮連續空白以便比對使用者自行輸入與紀錄回傳的文字（CLI 紀錄裡換行可能變成空白）。
String squashTeamText(String text) => text.replaceAll(_teamSpaces, ' ').trim();

/// 分隔的那一行（前後的換行在有的 CLI 紀錄裡是空白：經終端送進去的多行字，換行會變成空白）。
/// 匹配前經 [FoldedTeamText] 折疊，繁體的「以下是使用者的訊息：」「以下是用戶的消息：」「以下是本次的訊息：」等統一折疊為單一簡體寫法。
final _userLine = RegExp('\\s*${RegExp.escape(teamUserLine)}\\s*');
final _memberOrUserLine = RegExp('\\s*(?:${RegExp.escape(teamUserLine)}|${RegExp.escape(teamMemberLine)})\\s*');

/// 段落開頭找固定標頭（於已折疊的簡體文字上比對）：在最前面，或前面是換行、空白。團隊說明裡行中提到的不算。找不到時是 -1。
int _headAt(String folded, String head) {
  var at = folded.indexOf(head);
  while (at > 0 && folded[at - 1].trim().isNotEmpty) {
    at = folded.indexOf(head, at + 1);
  }
  return at;
}

/// 在已折疊文字的段落開頭找多個候選標頭中最早出現的位置與長度（找不到時回傳 null）。
({int at, int length})? _anyHeadAt(String folded, List<String> heads) {
  ({int at, int length})? best;
  for (final head in heads) {
    final at = _headAt(folded, head);
    if (at >= 0 && (best == null || at < best.at || (at == best.at && head.length > best.length))) {
      best = (at: at, length: head.length);
    }
  }
  return best;
}

bool _startsWithAnyHead(String folded, List<String> heads) => heads.any(folded.startsWith);

int _noticeAt(String folded) => _anyHeadAt(folded, const [teamNoticeHead, teamPlainNoticeHead])?.at ?? -1;
int _watchdogAt(String folded) => _anyHeadAt(folded, const [teamWatchdogHead, teamPlainWatchdogHead])?.at ?? -1;

/// 判斷原始文字開頭是否像自動發送系統標頭（同時涵蓋舊「【Tap-Code …】」、新無產品名「【…】」、繁體寫法、
/// 舊版 `[验证结果]` 與交接包 `[团队交接包 | `）。供成員／一般會話判斷是否需核對使用者自打清單。
bool looksLikeTeamSystemHead(String text) {
  if (text.startsWith(teamHeadPrefix)) return true;
  final trimmed = text.trimLeft();
  if (_startsWithHandoffHead(trimmed)) return true;
  final lineEnd = text.indexOf('\n');
  final firstLine = lineEnd < 0 ? text : text.substring(0, lineEnd);
  final headFolded = foldTeamZh(firstLine.endsWith('\r') ? firstLine.substring(0, firstLine.length - 1) : firstLine);
  if (_legacyDirectVerify.hasMatch(headFolded)) return true;
  for (final def in _headerDefs) {
    if (_startsWithAnyHead(headFolded, def.heads)) return true;
  }
  return false;
}

/// 這段話是不是自動接上的開頭（同時認得舊「【Tap-Code …】」、新無產品名「【…】」、繁體寫法與舊版直接驗證結果）。
bool _tapHead(String text) {
  if (text.startsWith(teamHeadPrefix)) return true;
  final lineEnd = text.indexOf('\n');
  final firstLine = lineEnd < 0 ? text : text.substring(0, lineEnd);
  final headFolded = foldTeamZh(firstLine.endsWith('\r') ? firstLine.substring(0, firstLine.length - 1) : firstLine);
  if (_legacyDirectVerify.hasMatch(headFolded)) return true;
  for (final def in _headerDefs) {
    if (_startsWithAnyHead(headFolded, def.heads)) return true;
  }
  return false;
}

bool _isSafeUtf16Boundary(String text, int index) {
  if (index < 0 || index > text.length) return false;
  if (index == 0 || index == text.length) return true;
  final prev = text.codeUnitAt(index - 1);
  final next = text.codeUnitAt(index);
  return !(prev >= 0xD800 && prev <= 0xDBFF && next >= 0xDC00 && next <= 0xDFFF);
}

/// 依後端給的 UTF-16 `bodyStart` 截取前言原文；`bodyStart` 省略、超出範圍或切在代理對中間時退回完整 [text]，
/// 確保展開前言仍可閱讀內容且不拋出索引例外（正文顯示一律以 `preface.body` 為準）。
String _originPrefaceText(String text, MessagePreface preface) {
  final start = preface.bodyStart;
  if (start == null || !_isSafeUtf16Boundary(text, start)) return text;
  return text.substring(0, start).trimRight();
}

/// 從 `origin.sections` 直接按 UTF-16 範圍切片；任一區間越界、重疊或切在代理對中間時回傳 null（退回文字拆段）。
List<TeamPromptSection>? _sectionsFromOrigin(String text, List<MessageSection>? rawSections) {
  if (rawSections == null || rawSections.isEmpty) return null;
  final out = <TeamPromptSection>[];
  var lastEnd = 0;
  for (final sec in rawSections) {
    if (sec.start < lastEnd ||
        sec.end > text.length ||
        sec.start >= sec.end ||
        !_isSafeUtf16Boundary(text, sec.start) ||
        !_isSafeUtf16Boundary(text, sec.end)) {
      return null;
    }
    final slice = text.substring(sec.start, sec.end).trim();
    if (slice.isNotEmpty) {
      out.add(TeamPromptSection(kind: sec.kind, text: slice));
    }
    lastEnd = sec.end;
  }
  return out.isEmpty ? null : out;
}

/// 退回文字規則拆段（無 `origin.sections` 時使用）：依折疊後的新舊標頭位置切出各自動段落，保留原文字元（含繁體原文）。
List<TeamPromptSection> _sectionsFromText(String text, {bool allowMemberLine = false, FoldedTeamText? folded}) {
  if (text.trim().isEmpty) return const [];
  final foldedText = folded ?? FoldedTeamText(text);
  final f = foldedText.text;

  // 若有「以下是用户的消息：」或「以下是本次的消息：」分隔行，原則上只拆分隔行之前的前言段落；
  // 唯一例外是分隔行後方緊接直接送達的驗證結果，會一併收為 verify 段落。
  final divider = (allowMemberLine ? _memberOrUserLine : _userLine).firstMatch(f);
  var scanEnd = divider == null ? f.length : divider.start;
  final hits = <({int start, int length, String kind})>[];
  for (final def in _headerDefs) {
    for (final head in def.heads) {
      var pos = f.indexOf(head);
      while (pos >= 0 && pos < scanEnd) {
        // 驗證結果只在開頭（或下方分隔行後方）有效，避免把成員結論裡引用的「【验证结果】」誤切出來。
        final ok = def.kind == 'verify' ? pos == 0 : (pos == 0 || f[pos - 1].trim().isEmpty);
        if (ok) {
          hits.add((start: pos, length: head.length, kind: def.kind));
        }
        pos = f.indexOf(head, pos + 1);
      }
    }
  }
  // 舊版無括號行首 `[验证结果]`（在開頭或分隔行後方）。
  if (_legacyDirectVerify.hasMatch(f)) {
    hits.add((start: 0, length: '[验证结果]'.length, kind: 'verify'));
  }
  int? trailingVerifyStart;
  if (divider != null) {
    final tail = f.substring(divider.end);
    if (_startsWithAnyHead(tail, const [teamVerifyHead, teamPlainVerifyHead]) || _legacyDirectVerify.hasMatch(tail)) {
      trailingVerifyStart = divider.end;
    }
  }
  if (hits.isEmpty && trailingVerifyStart == null) return const [];

  // 同一位置若多個標頭重疊（例如「【团队规则已更新】」與「【团队规则】」），保留較長者；
  // 且進入 notice／watchdog／verify 主體段落後不再把內文（例如成員結論引用標頭）切出新段。
  hits.sort((a, b) => a.start != b.start ? a.start.compareTo(b.start) : b.length.compareTo(a.length));
  final deduped = <({int start, int length, String kind})>[];
  for (final h in hits) {
    if (deduped.isNotEmpty && h.start < deduped.last.start + deduped.last.length) continue;
    deduped.add(h);
    if (h.kind == 'notice' || h.kind == 'watchdog' || h.kind == 'verify') break;
  }

  final out = <TeamPromptSection>[];
  for (var i = 0; i < deduped.length; i++) {
    final start = deduped[i].start;
    final end = i + 1 < deduped.length ? deduped[i + 1].start : scanEnd;
    final slice = foldedText.sliceOrigin(start, end).trim();
    if (slice.isNotEmpty) {
      out.add(TeamPromptSection(kind: deduped[i].kind, text: slice));
    }
  }
  if (trailingVerifyStart != null) {
    final slice = foldedText.sliceOrigin(trailingVerifyStart).trim();
    if (slice.isNotEmpty) {
      out.add(TeamPromptSection(kind: 'verify', text: slice));
    }
  }
  return out;
}

({
  bool briefing,
  bool rules,
  bool rulesUpdated,
  bool role,
  bool roleUpdated,
  bool resource,
  bool privateReview,
  bool notice,
  bool watchdog,
  bool continued,
})
_sectionKindFlags(Iterable<String> kinds) {
  final set = kinds.toSet();
  return (
    briefing: set.contains('briefing'),
    rules: set.contains('rules'),
    rulesUpdated: set.contains('rules_update'),
    role: set.contains('role'),
    roleUpdated: set.contains('role_update'),
    resource: set.contains('resource'),
    privateReview: set.contains('private_review'),
    notice: set.contains('notice'),
    watchdog: set.contains('watchdog'),
    continued: set.contains('continued'),
  );
}

/// 依後端標明的 [MessageOrigin] 建立 [LeaderPrompt]：直接以結構化來源、種類、前言分界與 `sections` 為準，
/// 不掃描正文開頭或分隔行來判斷來源；未知或缺少 `kind` 時退回文字辨識。
LeaderPrompt _leaderPromptFromOrigin(
  String text,
  MessageOrigin origin, {
  bool hasImages = false,
  bool allowMemberLine = false,
}) {
  final originSections = _sectionsFromOrigin(text, origin.sections);
  final hasOriginSections = originSections != null && originSections.isNotEmpty;

  String? firstSectionText(String kind) {
    if (!hasOriginSections) return null;
    for (final s in originSections) {
      if (s.kind == kind) return s.text;
    }
    return null;
  }

  final allKinds = <String>[
    ...?origin.preface?.kinds,
    if (hasOriginSections) ...[for (final s in originSections) s.kind],
  ];
  final sf = _sectionKindFlags(allKinds);

  LeaderPrompt withPrefacePrompt(MessagePreface preface) {
    final prefText = _originPrefaceText(text, preface);
    final prefSections = hasOriginSections
        ? [
            for (final s in originSections)
              if (s.kind != 'dispatch') s,
          ]
        : _sectionsFromText(prefText, allowMemberLine: allowMemberLine);
    final noticeText = firstSectionText('notice') ?? prefText;
    final foldedNotice = foldTeamZh(noticeText);
    final flags = _sectionKindFlags([
      ...preface.kinds,
      if (hasOriginSections) ...[for (final s in prefSections) s.kind],
    ]);
    final hasKnownKind =
        flags.briefing || flags.rules || flags.rulesUpdated || flags.role || flags.roleUpdated || flags.notice;
    final isReview = flags.notice && _matchesReviewRequest(foldedNotice, fromSection: hasOriginSections);
    return LeaderPrompt(
      kind: LeaderPromptKind.withPreface,
      body: preface.body,
      preface: prefText,
      sections: prefSections,
      briefing: flags.briefing || !hasKnownKind,
      rules: flags.rules,
      rulesUpdated: flags.rulesUpdated,
      role: flags.role,
      roleUpdated: flags.roleUpdated,
      notice: flags.notice,
      notices: !flags.notice || isReview ? 0 : _noticeLines(noticeText, fromSection: hasOriginSections).length,
      review: isReview ? _reviewItems(noticeText).length : 0,
      reviewRequest: isReview,
      continued: isReview && _matchesReviewContinued(foldedNotice, fromSection: hasOriginSections),
    );
  }

  LeaderPrompt emptyPrefaceCard(MessagePreface preface) {
    final prefText = _originPrefaceText(text, preface);
    final prefSections = hasOriginSections
        ? [
            for (final s in originSections)
              if (s.kind != 'dispatch') s,
          ]
        : _sectionsFromText(prefText, allowMemberLine: allowMemberLine);
    final noticeText = firstSectionText('notice') ?? prefText;
    final foldedNotice = foldTeamZh(noticeText);
    final flags = _sectionKindFlags([
      ...preface.kinds,
      if (hasOriginSections) ...[for (final s in prefSections) s.kind],
    ]);
    final hasKnownKind =
        flags.briefing || flags.rules || flags.rulesUpdated || flags.role || flags.roleUpdated || flags.notice;
    final isReview = flags.notice && _matchesReviewRequest(foldedNotice, fromSection: hasOriginSections);
    return LeaderPrompt(
      kind: LeaderPromptKind.preface,
      body: '',
      preface: prefText,
      sections: prefSections,
      briefing: flags.briefing || !hasKnownKind,
      rules: flags.rules,
      rulesUpdated: flags.rulesUpdated,
      role: flags.role,
      roleUpdated: flags.roleUpdated,
      notice: flags.notice,
      notices: !flags.notice || isReview ? 0 : _noticeLines(noticeText, fromSection: hasOriginSections).length,
      review: isReview ? _reviewItems(noticeText).length : 0,
      reviewRequest: isReview,
      continued: isReview && _matchesReviewContinued(foldedNotice, fromSection: hasOriginSections),
    );
  }

  if (origin.isUser) {
    final preface = origin.preface;
    if (preface == null) return LeaderPrompt(kind: LeaderPromptKind.plain, body: text);
    return withPrefacePrompt(preface);
  }

  // source == 'tapcode'
  final preface = origin.preface;
  final sections = hasOriginSections ? originSections : _sectionsFromText(text, allowMemberLine: allowMemberLine);
  switch (origin.kind) {
    case 'dispatch':
      if (preface == null) return LeaderPrompt(kind: LeaderPromptKind.plain, body: text);
      if (preface.body.trim().isEmpty && !hasImages) return emptyPrefaceCard(preface);
      return withPrefacePrompt(preface);
    case 'handoff':
      // 僅以「[团队交接包 | 」（含繁體）開頭的系統交接訊息畫成「团队交接包」卡片；
      // 後端同樣標成 handoff 的交接說明草稿提示照既有行為畫成一般訊息。
      final bodyText = (firstSectionText('handoff') ?? preface?.body ?? text).trimLeft();
      if (!_startsWithHandoffHead(bodyText)) {
        if (preface == null) return LeaderPrompt(kind: LeaderPromptKind.plain, body: text);
        return withPrefacePrompt(preface);
      }
      return LeaderPrompt(
        kind: LeaderPromptKind.handoff,
        body: '',
        preface: text,
        sections: sections,
        briefing: sf.briefing,
        rules: sf.rules,
        rulesUpdated: sf.rulesUpdated,
        role: sf.role,
        roleUpdated: sf.roleUpdated,
        handoff: parseTeamHandoffHeader(bodyText),
      );
    case 'notice':
      final noticeText = firstSectionText('notice') ?? preface?.body ?? text;
      final foldedBody = foldTeamZh(noticeText);
      final isReview = _matchesReviewRequest(foldedBody, fromSection: hasOriginSections);
      return LeaderPrompt(
        kind: LeaderPromptKind.notice,
        body: '',
        preface: text,
        sections: sections,
        briefing: sf.briefing,
        rules: sf.rules,
        rulesUpdated: sf.rulesUpdated,
        role: sf.role,
        roleUpdated: sf.roleUpdated,
        notice: true,
        notices: isReview ? 0 : _noticeLines(noticeText, fromSection: hasOriginSections).length,
        review: isReview ? _reviewItems(noticeText).length : 0,
        reviewRequest: isReview,
        continued: isReview && _matchesReviewContinued(foldedBody, fromSection: hasOriginSections),
      );
    case 'watchdog':
      final watchdogText = firstSectionText('watchdog') ?? preface?.body ?? text;
      return LeaderPrompt(
        kind: LeaderPromptKind.notice,
        body: '',
        preface: text,
        sections: sections,
        briefing: sf.briefing,
        rules: sf.rules,
        rulesUpdated: sf.rulesUpdated,
        role: sf.role,
        roleUpdated: sf.roleUpdated,
        watchdog: true,
        watchdogs: _watchdogLines(watchdogText, fromSection: hasOriginSections).length,
      );
    case 'verify':
      final verifyText = firstSectionText('verify') ?? preface?.body ?? text;
      return LeaderPrompt(
        kind: LeaderPromptKind.notice,
        body: '',
        preface: text,
        sections: sections,
        briefing: sf.briefing,
        rules: sf.rules,
        rulesUpdated: sf.rulesUpdated,
        role: sf.role,
        roleUpdated: sf.roleUpdated,
        notice: sf.notice,
        verify:
            _verifyOf(verifyText, allowMemberLine: allowMemberLine, fromSection: hasOriginSections) ??
            (name: '', status: ''),
      );
    case 'briefing':
      return LeaderPrompt(
        kind: LeaderPromptKind.preface,
        body: '',
        preface: text,
        sections: sections,
        briefing: true,
        rules: sf.rules,
        rulesUpdated: sf.rulesUpdated,
        role: sf.role,
        roleUpdated: sf.roleUpdated,
        notice: sf.notice,
      );
    case 'role':
      return LeaderPrompt(
        kind: LeaderPromptKind.preface,
        body: '',
        preface: text,
        sections: sections,
        briefing: sf.briefing,
        rules: sf.rules,
        rulesUpdated: sf.rulesUpdated,
        role: true,
        roleUpdated: sf.roleUpdated,
        notice: sf.notice,
      );
    case 'role_update':
      return LeaderPrompt(
        kind: LeaderPromptKind.preface,
        body: '',
        preface: text,
        sections: sections,
        briefing: sf.briefing,
        rules: sf.rules,
        rulesUpdated: sf.rulesUpdated,
        role: sf.role,
        roleUpdated: true,
        notice: sf.notice,
      );
    case 'rules':
      return LeaderPrompt(
        kind: LeaderPromptKind.preface,
        body: '',
        preface: text,
        sections: sections,
        briefing: sf.briefing,
        rules: true,
        rulesUpdated: sf.rulesUpdated,
        role: sf.role,
        roleUpdated: sf.roleUpdated,
        notice: sf.notice,
      );
    case 'rules_update':
      return LeaderPrompt(
        kind: LeaderPromptKind.preface,
        body: '',
        preface: text,
        sections: sections,
        briefing: sf.briefing,
        rules: sf.rules,
        rulesUpdated: true,
        role: sf.role,
        roleUpdated: sf.roleUpdated,
        notice: sf.notice,
      );
    case 'resource':
      return LeaderPrompt(kind: LeaderPromptKind.preface, body: '', preface: text, sections: sections, resource: true);
    case 'continued':
      final isReview = _matchesReviewContinued(foldTeamZh(text), fromSection: hasOriginSections);
      return LeaderPrompt(
        kind: LeaderPromptKind.preface,
        body: '',
        preface: text,
        sections: sections,
        briefing: sf.briefing,
        rules: sf.rules,
        rulesUpdated: sf.rulesUpdated,
        role: sf.role,
        roleUpdated: sf.roleUpdated,
        continued: true,
        reviewRequest: isReview,
        review: isReview ? _reviewItems(text).length : 0,
      );
    case 'private_review':
      return LeaderPrompt(
        kind: LeaderPromptKind.preface,
        body: '',
        preface: text,
        sections: sections,
        privateReview: true,
      );
    default:
      // 未知或缺少 kind 時：帶 preface 時優先照結構化前言分界保留正文（無正文且無圖才畫成說明卡）；
      // 無 preface 時退回文字辨識（來源已確定為 tapcode，不加 strictSystem），仍為 plain 才畫一般說明卡。
      if (preface != null) {
        return preface.body.trim().isEmpty && !hasImages ? emptyPrefaceCard(preface) : withPrefacePrompt(preface);
      }
      final fallback = leaderPrompt(text, hasImages: hasImages, allowMemberLine: allowMemberLine);
      if (fallback.kind != LeaderPromptKind.plain) return fallback;
      return LeaderPrompt(kind: LeaderPromptKind.preface, body: '', preface: text, sections: sections);
  }
}

/// 把統籌或成員收到的一則訊息拆成 Tap-Code 接上的部分與正文。
/// 若事件已帶後端標明的 [origin]，直接依結構化來源與前言分界呈現，不掃描文字開頭或分隔行；
/// 沒有 [origin]（舊紀錄或終端直接輸入）時退回文字辨識：後端接法是「接上的段落（以分隔的那一行結尾）\n正文」，
/// 認「【Tap-Code 」開頭與舊的角色說明開頭，拆不出時整段當正文（不丟字）。
/// [hasImages] 為真表示該則紀錄另含已拆出的使用者圖片：即使分隔行後方正文為空，仍屬使用者訊息（[LeaderPromptKind.withPreface]）。
/// [allowMemberLine] 為真時一併識別成員會話的分隔行「以下是本次的消息：」。
/// [strictSystem] 為真時（成員與一般會話）：無法從結構確認為 Tap-Code 自動送出的訊息一律保留為 [LeaderPromptKind.plain]，
/// 避免缺乏持久來源時把使用者自己輸入的「【Tap-Code …」誤收成系統卡片。
LeaderPrompt leaderPrompt(
  String text, {
  MessageOrigin? origin,
  bool Function(String body)? typed,
  bool hasImages = false,
  bool allowMemberLine = false,
  bool strictSystem = false,
}) {
  if (origin != null) {
    return _leaderPromptFromOrigin(text, origin, hasImages: hasImages, allowMemberLine: allowMemberLine);
  }
  if (typed?.call(text) ?? false) return LeaderPrompt(kind: LeaderPromptKind.plain, body: text);
  final trimmed = text.trimLeft();
  if (_startsWithHandoffHead(trimmed) && (!strictSystem || _isUnambiguousHandoff(trimmed))) {
    return LeaderPrompt(
      kind: LeaderPromptKind.handoff,
      body: '',
      preface: text,
      handoff: parseTeamHandoffHeader(trimmed),
    );
  }
  if (!_tapHead(text)) return LeaderPrompt(kind: LeaderPromptKind.plain, body: text);
  final foldedText = FoldedTeamText(text);
  // 沒有來源記錄時，只對上新無名標頭（非舊版「【Tap-Code …】」、舊版 `[验证结果]` 與舊「【角色说明】／【角色说明已更新】」）
  // 的訊息在統籌頁也套用嚴格結構檢查，避免使用者在終端自打「【团队通知】…」「【团队规则】…」被收成系統卡片；
  // 舊紀錄標頭維持原本寬鬆辨識不受影響。
  final isLegacyHead =
      text.startsWith(teamHeadPrefix) ||
      _legacyDirectVerify.hasMatch(foldedText.text) ||
      _startsWithAnyHead(foldedText.text, const [teamPlainRoleHead, teamPlainRoleUpdatedHead]);
  final requireStrict = strictSystem || !isLegacyHead;
  LeaderPrompt make(
    LeaderPromptKind kind,
    String preface,
    String body, {
    String? foldedPreface,
    FoldedTeamText? fullFolded,
    ({String name, String status})? verify,
    bool verifyComputed = false,
  }) {
    final preFolded = fullFolded ?? (identical(preface, text) ? foldedText : null);
    final foldedPref = foldedPreface ?? preFolded?.text ?? foldTeamZh(preface);
    final at = _noticeAt(foldedPref);
    final wdAt = _watchdogAt(foldedPref);
    final isReview = _reviewRequest.hasMatch(foldedPref);
    final parsedSections = _sectionsFromText(preface, allowMemberLine: allowMemberLine, folded: preFolded);
    return LeaderPrompt(
      kind: kind,
      body: body,
      preface: preface,
      sections: parsedSections,
      briefing: _anyHeadAt(foldedPref, const [teamBriefingHead, teamPlainBriefingHead]) != null,
      rules: _anyHeadAt(foldedPref, const [teamRulesHead, teamPlainRulesHead]) != null,
      rulesUpdated: _anyHeadAt(foldedPref, const [teamRulesUpdatedHead, teamPlainRulesUpdatedHead]) != null,
      role: _anyHeadAt(foldedPref, const [teamRoleHead, teamPlainRoleHead]) != null,
      roleUpdated: _anyHeadAt(foldedPref, const [teamRoleUpdatedHead, teamPlainRoleUpdatedHead]) != null,
      resource: _anyHeadAt(foldedPref, const [teamResourceHead, teamPlainResourceHead]) != null,
      privateReview: _anyHeadAt(foldedPref, const [teamPrivateReviewHead, teamPlainPrivateReviewHead]) != null,
      notice: at >= 0,
      notices: at < 0 || isReview ? 0 : _noticeLines(preface, folded: preFolded).length,
      watchdog: wdAt >= 0,
      watchdogs: wdAt < 0 ? 0 : _watchdogLines(preface, folded: preFolded).length,
      verify: verifyComputed ? verify : _verifyOf(preface, allowMemberLine: allowMemberLine, folded: preFolded),
      review: isReview ? _reviewItems(preface, folded: preFolded).length : 0,
      reviewRequest: isReview,
      continued:
          _startsWithAnyHead(foldedPref, const [teamContinuedHead, teamPlainContinuedHead]) ||
          _reviewContinued.hasMatch(foldedPref),
    );
  }

  final match = (allowMemberLine ? _memberOrUserLine : _userLine).firstMatch(foldedText.text);
  if (match != null) {
    final splitEnd = foldedText.originIndex(match.end);
    final body = text.substring(splitEnd);
    final prefacePart = text.substring(0, splitEnd).trimRight();
    final foldedPrefacePart = foldedText.text.substring(0, match.end).trimRight();
    if (strictSystem && !_hasKnownSystemHead(prefacePart, foldedPrefacePart, allowMemberLine: allowMemberLine)) {
      return LeaderPrompt(kind: LeaderPromptKind.plain, body: text);
    }
    // 統籌首次接收交接包時，前面可能附帶團隊說明與「以下是用户的消息：」，識別為系統交接包卡片而非使用者純文字氣泡。
    final bodyTrimmed = body.trimLeft();
    if (_startsWithHandoffHead(bodyTrimmed) &&
        !(typed?.call(body) ?? false) &&
        (!strictSystem || _isUnambiguousHandoff(bodyTrimmed))) {
      final foldedAll = foldedText.text;
      return LeaderPrompt(
        kind: LeaderPromptKind.handoff,
        body: '',
        preface: text,
        sections: _sectionsFromText(text, allowMemberLine: allowMemberLine, folded: foldedText),
        briefing: _anyHeadAt(foldedAll, const [teamBriefingHead, teamPlainBriefingHead]) != null,
        rules: _anyHeadAt(foldedAll, const [teamRulesHead, teamPlainRulesHead]) != null,
        rulesUpdated: _anyHeadAt(foldedAll, const [teamRulesUpdatedHead, teamPlainRulesUpdatedHead]) != null,
        role: _anyHeadAt(foldedAll, const [teamRoleHead, teamPlainRoleHead]) != null,
        roleUpdated: _anyHeadAt(foldedAll, const [teamRoleUpdatedHead, teamPlainRoleUpdatedHead]) != null,
        handoff: parseTeamHandoffHeader(body),
      );
    }
    // 後端只有驗證結果會接在這一行後面：其他標頭開頭的、或跟你送出的訊息一樣的，都是你打的字。
    final bodyFolded = foldedText.text.substring(match.end);
    final verifyIsLegacy =
        _startsWithAnyHead(bodyFolded, const [teamVerifyHead]) || _legacyDirectVerify.hasMatch(bodyFolded);
    if ((verifyIsLegacy || _startsWithAnyHead(bodyFolded, const [teamPlainVerifyHead])) &&
        !(typed?.call(body) ?? false) &&
        (!(strictSystem || !verifyIsLegacy) || _isUnambiguousVerify(bodyFolded))) {
      return make(LeaderPromptKind.notice, text, '', fullFolded: foldedText);
    }
    return make(
      body.trim().isEmpty && !hasImages ? LeaderPromptKind.preface : LeaderPromptKind.withPreface,
      prefacePart,
      body.trim().isEmpty ? '' : body,
      foldedPreface: foldedPrefacePart,
    );
  }
  // 沒有分隔的那一行：有進展通知、看守通知或驗證結果時是只有通知的那一則（可能接著角色說明的更新），其他是說明拆開送出的前面幾則。
  final verify = _verifyOf(text, allowMemberLine: allowMemberLine, folded: foldedText);
  final notice = _noticeAt(foldedText.text) >= 0 || _watchdogAt(foldedText.text) >= 0 || verify != null;
  final candidate = make(
    notice ? LeaderPromptKind.notice : LeaderPromptKind.preface,
    text,
    '',
    fullFolded: foldedText,
    verify: verify,
    verifyComputed: true,
  );
  if (requireStrict && !_isUnambiguousStandalone(foldedText.text, candidate)) {
    return LeaderPrompt(kind: LeaderPromptKind.plain, body: text);
  }
  return candidate;
}

final _verifySingleLine = RegExp(
  '^(?:${RegExp.escape(teamVerifyHead)}|${RegExp.escape(teamPlainVerifyHead)}|\\[验证结果\\]\\s+)(.+?) · (?:通过|失败|已中断)(?: · 用时 \\d+ 分钟)?\\s*\$',
);
// 後端 `teams/verify.rs` 的失敗日誌結尾固定為空行加反引號路徑（`\n\n日志：\`...\``）；
// 若終端紀錄將換行壓成單行空白，則要求「空白＋日志：\`...\`」結尾，避免誤判使用者「请看日志：…」提問。
final _verifyLogTailMultiline = RegExp(r'\r?\n\r?\n日志：`[^`]+`\s*$');
final _verifyLogTailFlattened = RegExp(r'\s日志：`[^`]+`\s*$');
// 後端 `teams/member_limits.rs` 的三種資源提醒皆為單行並固定以「编译、测试与预览请放到编译机执行。」結尾。
final _resourceNoticeExact = RegExp(
  '^(?:${RegExp.escape(teamResourceHead)}|${RegExp.escape(teamPlainResourceHead)})(?:本会话有 \\d+ 个进程[^\\r\\n]*|所有成员合计内存已达上限[^\\r\\n]*)编译、测试与预览请放到编译机执行。\\s*\$',
);
// 後端 `teams/reviews.rs` 的私人評價最後一段固定帶負數收據編號與 `team review-reflect` 命令；中間拆段接近單則長度上限。
final _privateReviewLast = RegExp(
  '^(?:${RegExp.escape(teamPrivateReviewHead)}|${RegExp.escape(teamPlainPrivateReviewHead)})\\s+-?\\d+(?:\\r?\\n|\\s+)[\\s\\S]*\\bteam\\s+review-reflect\\b',
);
final _privateReviewChunk = RegExp(
  '^(?:${RegExp.escape(teamPrivateReviewHead)}|${RegExp.escape(teamPlainPrivateReviewHead)})\\r?\\n',
);

bool _hasKnownSystemHead(String preface, String folded, {required bool allowMemberLine}) =>
    _anyHeadAt(folded, const [teamBriefingHead, teamPlainBriefingHead]) != null ||
    _anyHeadAt(folded, const [teamRulesHead, teamPlainRulesHead]) != null ||
    _anyHeadAt(folded, const [teamRulesUpdatedHead, teamPlainRulesUpdatedHead]) != null ||
    _anyHeadAt(folded, const [teamRoleHead, teamPlainRoleHead]) != null ||
    _anyHeadAt(folded, const [teamRoleUpdatedHead, teamPlainRoleUpdatedHead]) != null ||
    _anyHeadAt(folded, const [teamResourceHead, teamPlainResourceHead]) != null ||
    _anyHeadAt(folded, const [teamPrivateReviewHead, teamPlainPrivateReviewHead]) != null ||
    _noticeAt(folded) >= 0 ||
    _watchdogAt(folded) >= 0 ||
    _verifyOf(preface, allowMemberLine: allowMemberLine) != null ||
    _startsWithAnyHead(folded, const [teamContinuedHead, teamPlainContinuedHead]) ||
    _reviewRequest.hasMatch(folded);

/// 嚴格模式下辨識後端產生的團隊交接包首行：首行須以 `]` 完整收尾（後方不得緊接提問），且包含「方向：」「分段：」或「任期：」欄位。
bool _isUnambiguousHandoff(String trimmed) {
  final lineEnd = trimmed.indexOf('\n');
  final firstLine = (lineEnd < 0 ? trimmed : trimmed.substring(0, lineEnd)).trimRight();
  if (!_startsWithHandoffHead(firstLine) || !firstLine.endsWith(']')) return false;
  final meta = parseTeamHandoffHeader(firstLine);
  return meta != null && (meta.direction != null || meta.segment != null || meta.termId != null);
}

/// 後端 `teams/verify.rs` 送出的直接驗證結果要麼是單行（通過／簡版），要麼於失敗／中斷時以空行加「日志：`…`」結尾。
bool _isUnambiguousVerify(String folded) {
  if (_verifySingleLine.hasMatch(folded)) return true;
  return folded.contains('\n') ? _verifyLogTailMultiline.hasMatch(folded) : _verifyLogTailFlattened.hasMatch(folded);
}

/// 在沒有持久來源可查時，嚴格判斷無分隔行的訊息是否確實符合後端自動送出的系統格式；不確定時寧可保留為使用者氣泡。
bool _isUnambiguousStandalone(String folded, LeaderPrompt p) {
  if (p.verify != null) return _isUnambiguousVerify(folded);
  if (p.notice) {
    return folded.contains('由 Tap-Code 自动发送，不是用户的消息') ||
        folded.contains('自动发送，不是用户的消息') ||
        _reviewRequest.hasMatch(folded);
  }
  if (p.watchdog) return folded.contains('以下任务需要关注');
  // 沒有分隔行的續段僅來自 split_preface 的中間段（約 7984 字）；末段帶分隔行已由分隔行分支處理。
  if (p.continued) {
    return _startsWithAnyHead(folded, const [teamContinuedHead, teamPlainContinuedHead]) && folded.length >= 7000;
  }
  if (p.resource) return _resourceNoticeExact.hasMatch(folded);
  if (p.privateReview) {
    return _privateReviewLast.hasMatch(folded) || (_privateReviewChunk.hasMatch(folded) && folded.length >= 7000);
  }
  // 獨立的團隊說明／規則／角色說明由後端 briefing_for 產生時一律以分隔行結尾，唯有超過 8000 字被 split_preface 切開的
  // 第一段（約 7984 字）才沒有分隔行；短句無分隔行多半是使用者引用標頭提問，保留為使用者訊息。
  if (p.briefing || p.rules || p.rulesUpdated || p.role || p.roleUpdated) {
    return folded.length >= 7000;
  }
  return false;
}

/// 驗證結果的那一行：「【验证结果】后端测试 · 通过 · 用时 4 分钟」「【Tap-Code 验证结果】…」或通知裡彙總的
/// 「[验证结果] …」（於折疊文字上比對，名稱照原文切出，結果固定為簡體「通过」「失败」「已中断」）。
final _verifyLine = RegExp(
  '((?:${RegExp.escape(teamVerifyHead)}|${RegExp.escape(teamPlainVerifyHead)}|\\[验证结果\\])\\s*)(.+?)( · (通过|失败|已中断)(?: · (用时 \\d+ 分钟))?)',
);
final _verifyLineFromSection = RegExp(r'((?:【[^】\r\n]+】|\[验证结果\])\s*)(.+?)( · (通过|失败|已中断)(?: · (用时 \d+ 分钟))?)');

({String name, String status, String? duration})? _parseVerifyLine(
  String source, {
  FoldedTeamText? folded,
  bool fromSection = false,
}) {
  final foldedSource = folded ?? FoldedTeamText(source);
  final match = (fromSection ? _verifyLineFromSection : _verifyLine).firstMatch(foldedSource.text);
  if (match == null) return null;
  final nameStart = match.start + match.group(1)!.length;
  final nameEnd = nameStart + match.group(2)!.length;
  return (name: foldedSource.sliceOrigin(nameStart, nameEnd), status: match.group(4)!, duration: match.group(5));
}

int _verifyStartAt(String text, {bool allowMemberLine = false, FoldedTeamText? folded}) {
  final foldedText = folded ?? FoldedTeamText(text);
  if (_startsWithAnyHead(foldedText.text, const [teamVerifyHead, teamPlainVerifyHead]) ||
      _legacyDirectVerify.hasMatch(foldedText.text)) {
    return 0;
  }
  final line = (allowMemberLine ? _memberOrUserLine : _userLine).firstMatch(foldedText.text);
  if (line != null) {
    final tail = foldedText.text.substring(line.end);
    if (_startsWithAnyHead(tail, const [teamVerifyHead, teamPlainVerifyHead]) || _legacyDirectVerify.hasMatch(tail)) {
      return foldedText.originIndex(line.end);
    }
  }
  return -1;
}

/// 直接送給要求者的驗證結果的名稱與結果。`fromSection` 為真時已由 `origin.sections` 切出驗證段，不依賴特定標頭字樣。
({String name, String status})? _verifyOf(
  String text, {
  bool allowMemberLine = false,
  FoldedTeamText? folded,
  bool fromSection = false,
}) {
  if (fromSection) {
    final parsed = _parseVerifyLine(text, folded: folded, fromSection: true);
    return parsed == null ? (name: '', status: '') : (name: parsed.name, status: parsed.status);
  }
  final at = _verifyStartAt(text, allowMemberLine: allowMemberLine, folded: folded);
  if (at < 0) return null;
  final parsed = at == 0 ? _parseVerifyLine(text, folded: folded) : _parseVerifyLine(text.substring(at));
  return parsed == null ? (name: '', status: '') : (name: parsed.name, status: parsed.status);
}

/// 評價請求（後端 `teams/reviews.rs` 的 `notice_parts`）：開頭一句、續段多一行「（续）」、每位成員一行（於折疊文字上比對）。
final _reviewRequest = RegExp(
  '(?:${RegExp.escape(teamNoticeHead)}|${RegExp.escape(teamPlainNoticeHead)})用户请求评价成员（请求 ID：([^）]+)）',
);
final _reviewContinued = RegExp(
  '(?:${RegExp.escape(teamNoticeHead)}|${RegExp.escape(teamPlainNoticeHead)})用户请求评价成员（请求 ID：[^）]+）。?\\s*（续）',
);
final _reviewRequestSection = RegExp(r'用户请求评价成员（请求 ID：([^）]+)）');
final _reviewContinuedSection = RegExp(r'用户请求评价成员（请求 ID：[^）]+）。?\s*（续）');
final _reviewMembers = RegExp('((?:^|\\s)成员「)(.+?)(」（会话 ID：([^）]+)）：)');

bool _matchesReviewRequest(String folded, {bool fromSection = false}) =>
    fromSection ? _reviewRequestSection.hasMatch(folded) : _reviewRequest.hasMatch(folded);

bool _matchesReviewContinued(String folded, {bool fromSection = false}) =>
    fromSection ? _reviewContinuedSection.hasMatch(folded) : _reviewContinued.hasMatch(folded);

/// 輪次導覽（右側的刻度、懸停的預覽、手機的清單）寫的提問：接著你的訊息時寫你打的字，只有通知或說明時寫小標
/// （「团队通知 · 1 条成员进展」「附带团队说明」），不寫 Tap-Code 接上的原文。你自己打的、以「【Tap-Code 」開頭的訊息
/// （[typed]，跟團隊時間線上你送出的那一則比對）照你的字寫，跟對話裡的泡泡一致。
String leaderRailText(String text, {MessageOrigin? origin, bool Function(String body)? typed}) {
  if (origin == null && (typed?.call(text) ?? false)) return text;
  return leaderRailLabel(leaderPrompt(text, origin: origin, typed: origin == null ? typed : null), text);
}

/// [leaderRailText] 照已經拆好的 [prompt] 寫（頁面另外照事件改了條數時用）。
String leaderRailLabel(LeaderPrompt prompt, String text) {
  return switch (prompt.kind) {
    LeaderPromptKind.plain => text,
    LeaderPromptKind.withPreface => prompt.body,
    LeaderPromptKind.notice || LeaderPromptKind.preface || LeaderPromptKind.handoff => prompt.label,
  };
}

// ── 統籌頁的「对话」與「团队动态」分頁：將人機對話與團隊內部動態分離，避免混淆；
// 統籌的全部文字回覆留在「对话」，自動送出的通知在「对话」只顯示一行小字提示並於「团队动态」呈現完整卡片。
// 「对话」照時間順序是統籌的每一輪（Tap-Code 送來的
// 那一則在這裡只寫一行小字），「团队动态」只有卡片（通知本身、成員卡片與團隊事件），不再有統籌的回覆。 ──

/// 統籌頁的分頁；`flow` 是「流程」，`dashboard` 是「面板」，都不是對話，訊息不會歸到它們。
enum LeaderTab { chat, flow, team, dashboard }

/// 由儲存名稱還原統籌分頁；不認得時回傳 null。
LeaderTab? leaderTabFromName(String? name) => switch (name) {
  'chat' => LeaderTab.chat,
  'flow' => LeaderTab.flow,
  'team' => LeaderTab.team,
  'dashboard' => LeaderTab.dashboard,
  _ => null,
};

/// 統籌收到的一則訊息是誰送的（照 [leaderPrompt] 拆的結果）：你打的字（含前面接著團隊說明，或舊紀錄裡通知與你的訊息合在
/// 同一則的）是「对话」；只有通知、驗證結果、評價請求、休假的是「团队动态」（在那裡畫成卡片，「对话」裡寫一行小字）；只有
/// 說明（拆開送出的前面幾則）是 null，跟著下一輪。
LeaderTab? leaderTabOf(LeaderPrompt prompt) => switch (prompt.kind) {
  LeaderPromptKind.plain || LeaderPromptKind.withPreface || LeaderPromptKind.handoff => LeaderTab.chat,
  LeaderPromptKind.notice => LeaderTab.team,
  LeaderPromptKind.preface => null,
};

/// [splitLeaderRounds] 的結果。
class LeaderRounds {
  const LeaderRounds({required this.chat, required this.team, required this.teamTimes, this.cards = const {}});

  /// 「对话」：統籌的整條時間軸（原本那一份清單）。Tap-Code 送來的那幾則也在，畫成一行小字，下面照常接著統籌的回覆。
  final List<Item> chat;

  /// 「团队动态」：Tap-Code 送來的那幾則訊息本身（照原本的順序，一則一張卡片），不含統籌的回覆、工具與收尾列。
  final List<Item> team;

  /// 「团队动态」每一張卡片的時間（毫秒；沒有時間的不列），算未讀用：一則通知算一件。
  final List<int> teamTimes;

  /// 畫成卡片的那幾則（鍵）：「对话」裡寫一行小字。「团队动态」的篩選把卡片藏起來時（[team] 是空的）照樣是小字。
  final Set<String> cards;

  List<Item> of(LeaderTab tab) => tab == LeaderTab.team ? team : chat;

  /// 這一則在「团队动态」畫成卡片、在「对话」寫一行小字。
  bool isCard(String key) => cards.contains(key);

  /// 對話裡的一項在哪一個分頁（跨分頁跳轉先換過去）：成員卡片（`insert:` 開頭）與通知卡片（含目前在「成员」分組或篩選下
  /// 暫時隱藏者）都在「团队动态」，跳轉端先切換對應分組與篩選再定位；其他（你的訊息、統籌的回覆與工具）在「对话」；兩頁都沒有的是 null。
  LeaderTab? tabOf(String key) {
    if (key.startsWith('insert:')) return LeaderTab.team;
    if (cards.contains(key) || team.any((item) => item.key == key)) return LeaderTab.team;
    if (chat.any((item) => item.key == key)) return LeaderTab.chat;
    return null;
  }
}

/// 把統籌的時間軸分到兩個分頁（純函式）：「对话」是整條時間軸，「团队动态」挑出 Tap-Code 送來的那幾則（[tabOf] 是 team 的，
/// 以及跟著它們的說明），一則一張卡片。
///
/// 只有說明的那幾則照輪決定跟著誰。一輪從開始新一輪的提問或斜杠命令起，到下一輪開始之前（中途插入的訊息算在這一輪裡，
/// 跟 Conversation 的切法一樣）：這一輪有你的訊息或斜杠命令時跟著「对话」（照常畫在你的訊息前面），不然有通知時跟著
/// 「团队动态」；只有說明的跟著下一輪，後面還沒有下一輪時先算「团队动态」（說明送到一半）。第一輪之前的項目（那一輪的
/// 提問在更早、還沒讀進來的一段）照樣放「对话」，其中的說明不知道是哪一輪的，留在「对话」。
LeaderRounds splitLeaderRounds(List<Item> items, LeaderTab? Function(UserItem item) tabOf) {
  final starts = <int>[
    for (var index = 0; index < items.length; index++)
      if (items[index] is CommandItem || (items[index] is UserItem && !insertedAt(items, index))) index,
  ];
  int endOf(int round) => round + 1 < starts.length ? starts[round + 1] : items.length;
  // 每一則是誰送的只問一次（要比對團隊時間線與文字規則）；不是訊息的是 null。
  final senders = <LeaderTab?>[for (final item in items) item is UserItem ? tabOf(item) : null];
  LeaderTab? found(int round) {
    var team = false;
    for (var index = starts[round]; index < endOf(round); index++) {
      final item = items[index];
      if (item is CommandItem) return LeaderTab.chat;
      if (item is! UserItem) continue;
      final sender = senders[index];
      if (sender == LeaderTab.chat) return LeaderTab.chat;
      if (sender == LeaderTab.team) team = true;
    }
    return team ? LeaderTab.team : null;
  }

  final tabs = List<LeaderTab>.filled(starts.length, LeaderTab.team);
  LeaderTab? next;
  for (var round = starts.length - 1; round >= 0; round--) {
    next = found(round) ?? next ?? LeaderTab.team;
    tabs[round] = next;
  }
  final team = <Item>[];
  final teamTimes = <int>[];
  final cards = <String>{};
  var round = -1;
  for (var index = 0; index < items.length; index++) {
    if (round + 1 < starts.length && starts[round + 1] == index) round++;
    final item = items[index];
    if (item is! UserItem) continue;
    final sender = senders[index];
    // 通知一定是卡片（含你的那一輪裡中途插入的）；只有說明的跟著它那一輪。
    if (sender != LeaderTab.team && (sender != null || round < 0 || tabs[round] != LeaderTab.team)) continue;
    team.add(item);
    cards.add(item.key);
    if (item.at case final at?) teamTimes.add(at);
  }
  return LeaderRounds(chat: items, team: team, teamTimes: teamTimes, cards: cards);
}

/// 「对话」那一行小字寫的通知名稱（[prompt] 是 [leaderPrompt] 拆的結果，拆不出 Tap-Code 前言的派工是 null）：只有通知的
/// 那一則寫小標去掉開頭的「团队通知」（「2 条成员进展」「团队看守 · 1 项任务需关注」「验证结果 · 后端测试 · 通过」），
/// 只有說明的寫卡片的標題（「团队说明」「角色说明已更新」），派工寫「任务派工」。只有「团队通知」三個字時是空字串。
String leaderNoticeLineLabel(LeaderPrompt? prompt) {
  if (prompt == null) return '任务派工';
  switch (prompt.kind) {
    case LeaderPromptKind.notice:
      const head = '团队通知';
      final label = prompt.label;
      if (label == head) return '';
      return label.startsWith('$head · ') ? label.substring('$head · '.length) : label;
    case LeaderPromptKind.preface:
      return prompt.standaloneTitle;
    case LeaderPromptKind.plain || LeaderPromptKind.withPreface || LeaderPromptKind.handoff:
      return '任务派工';
  }
}

/// 「对话」那一行小字：「收到团队通知：2 条成员进展」（[label] 是空的時只寫「收到团队通知」）。
String leaderNoticeLineText(String label) => label.isEmpty ? '收到团队通知' : '收到团队通知：$label';

/// 判斷通知事件是否標明為保留原始換行與縮排的新格式（目前欄位暫定 `markdown == true`）。
bool isNoticeMarkdownEvent(TeamEvent? event) => event?.payload['markdown'] == true;

/// 統籌紀錄裡一則只有通知的訊息（時間 [at]）對應的團隊事件：帶 `notice: true`、不是跟你的訊息一起送的 `system` 事件，
/// 時間在這則訊息之前 60 秒內，取最近的一則（後端給送出時間之前的做法）；沒有時是 null。
/// [watchdog] 為 true 時只配對看守通知事件，為 false 時排除看守通知、評價請求與直接驗證結果事件。
TeamEvent? teamNoticeEvent(List<TeamEvent> events, int at, {bool watchdog = false}) {
  TeamEvent? found;
  for (final event in events) {
    if (!event.isLeaderNotice || event.payload['withMessage'] == true) continue;
    final isWatchdogEvent = event.payload['watchdog'] == true;
    if (isWatchdogEvent != watchdog) continue;
    if (!watchdog && (event.payload['reviewRequestId'] != null || event.payload['directVerification'] == true)) {
      continue;
    }
    final delivered = event.payload['deliveredAt'];
    final time = delivered is num ? delivered.toInt() : event.createdAt;
    if (time > at || at - time > 60000) continue;
    if (found == null || event.createdAt > found.createdAt) found = event;
  }
  return found;
}

/// 配對直接送達要求者的驗證結果事件（後端 `verify.rs` 插入的 `system` 事件帶 `directVerification == true`、不帶 `notice: true`，
/// 照 `sessionId`、`jobId` 與 `deliveredAt`／`createdAt` 60 秒窗口配對）。
TeamEvent? teamDirectVerifyEvent(List<TeamEvent> events, int at, {String? jobId, String? sessionId}) {
  TeamEvent? found;
  for (final event in events) {
    if (!event.isDirectVerification) continue;
    if (sessionId != null && sessionId.isNotEmpty && event.sessionId != sessionId) continue;
    if (jobId != null && jobId.isNotEmpty && event.payload['jobId'] != jobId) continue;
    final delivered = event.payload['deliveredAt'];
    final time = delivered is num ? delivered.toInt() : event.createdAt;
    if (time > at || at - time > 60000) continue;
    if (found == null || event.createdAt > found.createdAt) found = event;
  }
  return found;
}

/// 依評價請求原文中的請求 ID 配對對應的團隊事件（優先取 `notice: true` 的送達事件，供判斷新格式欄位使用）。
TeamEvent? teamReviewNoticeEvent(List<TeamEvent> events, String text) {
  final folded = foldTeamZh(text);
  final reqId = (_reviewRequest.firstMatch(folded) ?? _reviewRequestSection.firstMatch(folded))?.group(1);
  if (reqId == null || reqId.isEmpty) return null;
  TeamEvent? fallback;
  TeamEvent? delivered;
  for (final event in events) {
    if (event.payload['reviewRequestId'] != reqId) continue;
    if (event.isLeaderNotice) {
      if (delivered == null || event.createdAt > delivered.createdAt) delivered = event;
    } else {
      if (fallback == null || event.createdAt > fallback.createdAt) fallback = event;
    }
  }
  return delivered ?? fallback;
}

/// 一條進展的結果怎麼標：完成一輪（等統籌驗收）、通過、失敗或暫停、停止或取消、一般說明；休假與銷假、
/// 請統籌評價各有自己的圖示。
enum TeamNoticeTone { done, passed, failed, stopped, info, away, back, review }

/// 通知裡的一條成員進展，或附帶的一段說明（團隊說明、角色說明）。
class TeamNoticeItem {
  const TeamNoticeItem({
    required this.kind,
    required this.result,
    required this.tone,
    this.member = '',
    this.sessionId,
    this.taskId,
    this.taskCode,
    this.taskTitle,
    this.detail,
    this.content,
  });

  /// 後端的種類（`turn`、`verify`、`role_updated`…）；附帶的說明是 `briefing`、`rules`、`rules_updated`、`role`、`role_updated`、`continued`。
  final String kind;
  final String member;
  final String? sessionId;
  final String? taskId;
  final String? taskCode;
  final String? taskTitle;

  /// 結果的短句（「完成一轮工作」「验证失败」）與補充（結論、驗證名稱與用時）。
  final String result;
  final String? detail;

  /// 附帶段落的可展開正文內容（團隊說明、團隊規則、角色說明等）：非空時該列預設收起、點擊展開顯示此內容。
  final String? content;
  final TeamNoticeTone tone;
}

({String kind, String title, TeamNoticeTone tone})? _attachmentSectionMeta(String sectionKind) => switch (sectionKind) {
  'briefing' => (kind: 'briefing', title: '团队说明', tone: TeamNoticeTone.info),
  'rules' => (kind: 'rules', title: '团队规则', tone: TeamNoticeTone.info),
  'rules_update' => (kind: 'rules_updated', title: '团队规则已更新', tone: TeamNoticeTone.info),
  'role' => (kind: 'role', title: '角色说明', tone: TeamNoticeTone.info),
  'role_update' => (kind: 'role_updated', title: '角色说明已更新', tone: TeamNoticeTone.info),
  'resource' => (kind: 'resource', title: '资源提醒', tone: TeamNoticeTone.failed),
  'private_review' => (kind: 'private_review', title: '私人工作评价', tone: TeamNoticeTone.review),
  'continued' => (kind: 'continued', title: '附加内容（续）', tone: TeamNoticeTone.info),
  _ => null,
};

/// 卡片上的每一列：
/// - 優先依 [sections]（來自 `origin.sections`）拆段：附帶的團隊說明／規則／角色說明各列一筆並帶可展開的 [TeamNoticeItem.content]；
///   通知／驗證／看守段落直接以該段文本解析，不依賴標頭字樣。
/// - 沒有 [sections] 時退回同時認新舊與繁體標頭的文字拆段，同樣帶出各附帶段的可展開內容。
List<TeamNoticeItem> teamNoticeItems(
  String text, {
  List<Object?> entries = const [],
  List<TeamPromptSection> sections = const [],
  Duration? utcOffset,
  DateTime? nowLocal,
  bool allowMemberLine = false,
}) {
  TeamNoticeItem item(String line, Map? entry, {bool fromSection = false}) =>
      _noticeItem(line, entry, utcOffset: utcOffset, nowLocal: nowLocal, fromSection: fromSection);
  final maps = [
    for (final entry in entries)
      if (entry is Map) entry,
  ];
  final foldedText = FoldedTeamText(text);
  final folded = foldedText.text;
  final hasExplicitSections = sections.isNotEmpty;
  final resolvedSections = hasExplicitSections
      ? sections
      : _sectionsFromText(text, allowMemberLine: allowMemberLine, folded: foldedText);

  TeamPromptSection? findSection(String kind) {
    for (final s in resolvedSections) {
      if (s.kind == kind) return s;
    }
    return null;
  }

  final verifySec = findSection('verify');
  final noticeSec = findSection('notice');
  final watchdogSec = findSection('watchdog');

  final List<TeamNoticeItem> notices;
  if (verifySec != null || noticeSec != null || watchdogSec != null) {
    final collected = <TeamNoticeItem>[];
    for (final sec in resolvedSections) {
      switch (sec.kind) {
        case 'verify':
          collected.add(item(sec.text.split('\n').first, const {'kind': 'verify'}, fromSection: hasExplicitSections));
        case 'notice':
          final noticeFolded = FoldedTeamText(sec.text);
          if (_matchesReviewRequest(noticeFolded.text, fromSection: hasExplicitSections)) {
            collected.addAll(_reviewItems(sec.text, folded: noticeFolded));
          } else {
            final lines = _noticeLines(sec.text, folded: noticeFolded, fromSection: hasExplicitSections);
            collected.addAll(
              maps.isEmpty ? [for (final line in lines) item(line, null)] : _matchEntries(lines, maps, item),
            );
          }
        case 'watchdog':
          collected.addAll(_watchdogItems(sec.text, maps, fromSection: hasExplicitSections));
      }
    }
    notices = collected;
  } else {
    final verifyStart = _verifyStartAt(text, allowMemberLine: allowMemberLine, folded: foldedText);
    if (verifyStart >= 0) {
      notices = [
        item(text.substring(verifyStart).split('\n').first, const {'kind': 'verify'}),
      ];
    } else if (_reviewRequest.hasMatch(folded)) {
      notices = _reviewItems(text, folded: foldedText);
    } else if (_watchdogAt(folded) >= 0 && _noticeAt(folded) < 0) {
      notices = _watchdogItems(text, maps, folded: foldedText);
    } else {
      final lines = _noticeLines(text, folded: foldedText);
      notices = maps.isEmpty ? [for (final line in lines) item(line, null)] : _matchEntries(lines, maps, item);
    }
  }

  // 通知裡已經有「角色说明已更新」那一條（寫著是誰的、新的內容）時，開頭的角色說明不再另列一條。
  final roleNoticed = notices.any((item) => item.kind == 'role_updated');
  final isReviewNotice = notices.any((item) => item.kind == 'review');
  final attachments = <TeamNoticeItem>[];
  if (resolvedSections.isNotEmpty) {
    for (final sec in resolvedSections) {
      if (sec.kind == 'notice' ||
          sec.kind == 'watchdog' ||
          sec.kind == 'verify' ||
          sec.kind == 'dispatch' ||
          sec.kind == 'handoff') {
        continue;
      }
      if (roleNoticed && (sec.kind == 'role' || sec.kind == 'role_update')) continue;
      if (sec.kind == 'continued' && isReviewNotice) continue;
      final meta = _attachmentSectionMeta(sec.kind);
      if (meta == null) continue;
      final expandable = teamExpandableSectionKinds.contains(sec.kind);
      final body = expandable ? stripTeamSectionHeader(sec.text) : null;
      attachments.add(
        TeamNoticeItem(
          kind: meta.kind,
          result: meta.title,
          tone: meta.tone,
          content: (body != null && body.isNotEmpty) ? body : null,
        ),
      );
    }
  } else {
    if (_anyHeadAt(folded, const [teamBriefingHead, teamPlainBriefingHead]) != null) {
      attachments.add(const TeamNoticeItem(kind: 'briefing', result: '团队说明', tone: TeamNoticeTone.info));
    }
    if (_anyHeadAt(folded, const [teamRulesUpdatedHead, teamPlainRulesUpdatedHead]) != null) {
      attachments.add(const TeamNoticeItem(kind: 'rules_updated', result: '团队规则已更新', tone: TeamNoticeTone.info));
    } else if (_anyHeadAt(folded, const [teamRulesHead, teamPlainRulesHead]) != null) {
      attachments.add(const TeamNoticeItem(kind: 'rules', result: '团队规则', tone: TeamNoticeTone.info));
    }
    if (!roleNoticed) {
      if (_anyHeadAt(folded, const [teamRoleUpdatedHead, teamPlainRoleUpdatedHead]) != null) {
        attachments.add(const TeamNoticeItem(kind: 'role_updated', result: '角色说明已更新', tone: TeamNoticeTone.info));
      } else if (_anyHeadAt(folded, const [teamRoleHead, teamPlainRoleHead]) != null) {
        attachments.add(const TeamNoticeItem(kind: 'role', result: '角色说明', tone: TeamNoticeTone.info));
      }
    }
    if (_anyHeadAt(folded, const [teamResourceHead, teamPlainResourceHead]) != null) {
      attachments.add(const TeamNoticeItem(kind: 'resource', result: '资源提醒', tone: TeamNoticeTone.failed));
    }
    if (_anyHeadAt(folded, const [teamPrivateReviewHead, teamPlainPrivateReviewHead]) != null) {
      attachments.add(const TeamNoticeItem(kind: 'private_review', result: '私人工作评价', tone: TeamNoticeTone.review));
    }
  }
  return [...attachments, ...notices];
}

/// 事件的每一條找原文裡它的那一行：
/// 1. 驗證結果依序找 `[验证结果]`；
/// 2. 先在所有行與條目間配對完全相同的成員名（先連同任務代號，再允許原文未寫任務代號但不與其他任務代號衝突）；
/// 3. 仍未配對者才退回繁簡折疊等價比對，保留任務代號條件，且僅在無跨成員同名折疊衝突與唯一候選行時採用；
/// 4. 最後若帶任務代號且僅唯一未佔用行含該任務代號、且不屬於其他精確成員，才依任務代號補配。
/// 一行只給一條；結果不隨轉換引擎是否已載入而變。
List<TeamNoticeItem> _matchEntries(
  List<String> lines,
  List<Map> entries,
  TeamNoticeItem Function(String line, Map? entry) item,
) {
  final foldedLines = [for (final line in lines) foldTeamZh(line)];
  final lineCodes = [for (final f in foldedLines) _taskLabel.firstMatch(f)?.group(2)];
  final matched = List<int?>.filled(entries.length, null);
  final used = <int>{};

  final members = [for (final e in entries) (e['member'] as String? ?? '')];
  final foldedMembers = [for (final m in members) foldTeamZh(m)];
  final codes = [
    for (final e in entries)
      () {
        final raw = (e['taskCode'] as String?)?.trim();
        return raw == null || raw.isEmpty ? null : raw;
      }(),
  ];

  // 記錄每個折疊成員名在 entries 中對應到哪些不同的原始成員名（多於一位時不得走等價回退）。
  final namesByFolded = <String, Set<String>>{};
  final allExactMembers = <String>{};
  final codeCount = <String, int>{};
  for (var e = 0; e < entries.length; e++) {
    if (entries[e]['kind'] == 'verify') continue;
    final m = members[e];
    if (m.isNotEmpty) {
      allExactMembers.add(m);
      (namesByFolded[foldedMembers[e]] ??= <String>{}).add(m);
    }
    final c = codes[e];
    if (c != null) codeCount[c] = (codeCount[c] ?? 0) + 1;
  }

  int? findFirst(bool Function(int i) test) {
    for (var i = 0; i < lines.length; i++) {
      if (!used.contains(i) && test(i)) return i;
    }
    return null;
  }

  int? findUnique(bool Function(int i) test) {
    int? hit;
    for (var i = 0; i < lines.length; i++) {
      if (used.contains(i) || !test(i)) continue;
      if (hit != null) return null;
      hit = i;
    }
    return hit;
  }

  bool ownedByOtherExactMember(int lineIndex, String selfMember) {
    for (final other in allExactMembers) {
      if (other != selfMember && lines[lineIndex].contains('「$other」')) return true;
    }
    return false;
  }

  // 第 1 輪：驗證結果依序配對。
  for (var e = 0; e < entries.length; e++) {
    if (entries[e]['kind'] != 'verify') continue;
    final idx = findFirst((i) => foldedLines[i].contains('[验证结果]'));
    if (idx != null) {
      matched[e] = idx;
      used.add(idx);
    }
  }

  // 第 2 輪：完全相同的成員名 + 任務代號（或無任務代號）。
  for (var e = 0; e < entries.length; e++) {
    if (matched[e] != null || entries[e]['kind'] == 'verify' || members[e].isEmpty) continue;
    final m = members[e];
    final c = codes[e];
    final idx = findFirst((i) => lines[i].contains('「$m」') && (c == null || lines[i].contains(c)));
    if (idx != null) {
      matched[e] = idx;
      used.add(idx);
    }
  }

  // 第 3 輪：完全相同的成員名，原文未帶任務代號時補配（不得誤配到不同任務代號的行）。
  for (var e = 0; e < entries.length; e++) {
    if (matched[e] != null || entries[e]['kind'] == 'verify' || members[e].isEmpty) continue;
    final m = members[e];
    final c = codes[e];
    if (c == null) continue;
    final idx = findFirst((i) => lines[i].contains('「$m」') && lineCodes[i] == null);
    if (idx != null) {
      matched[e] = idx;
      used.add(idx);
    }
  }

  // 第 4 輪：繁簡折疊等價配對（保留任務代號條件；僅在無跨成員折疊撞名且候選行唯一時採用）。
  for (var e = 0; e < entries.length; e++) {
    if (matched[e] != null || entries[e]['kind'] == 'verify' || members[e].isEmpty) continue;
    final fm = foldedMembers[e];
    if ((namesByFolded[fm]?.length ?? 0) != 1) continue;
    final c = codes[e];
    final idx = findUnique(
      (i) =>
          foldedLines[i].contains('「$fm」') &&
          (c == null || lines[i].contains(c)) &&
          !ownedByOtherExactMember(i, members[e]),
    );
    if (idx != null) {
      matched[e] = idx;
      used.add(idx);
    }
  }

  // 第 5 輪：唯一任務代號回退（舊紀錄成員名經詞庫轉成異詞且未折回原名時，僅限任務代號唯一且不屬其他精確成員的行）。
  for (var e = 0; e < entries.length; e++) {
    if (matched[e] != null || entries[e]['kind'] == 'verify' || members[e].isEmpty) continue;
    final c = codes[e];
    if (c == null || codeCount[c] != 1) continue;
    final idx = findUnique((i) => foldedLines[i].contains('任务 $c') && !ownedByOtherExactMember(i, members[e]));
    if (idx != null) {
      matched[e] = idx;
      used.add(idx);
    }
  }

  return [for (var e = 0; e < entries.length; e++) item(matched[e] == null ? '' : lines[matched[e]!], entries[e])];
}

/// 評價請求的每一列：一位成員一列，寫這一段列了他幾項任務（「- T01 …」）。
/// 後端按長度切段時可能在前一段末尾留下沒有任何任務行的成員標題（任務全在下一則「（续）」裡），自動略過空殼列；
/// 計算任務數時排除成員最新結論內被壓成空白的 Markdown 清單「- 」。
List<TeamNoticeItem> _reviewItems(String text, {FoldedTeamText? folded}) {
  final foldedText = folded ?? FoldedTeamText(text);
  final members = _reviewMembers.allMatches(foldedText.text).toList();
  final items = <TeamNoticeItem>[];
  for (var i = 0; i < members.length; i++) {
    final end = i + 1 < members.length ? members[i + 1].start : foldedText.text.length;
    var seg = foldedText.text.substring(members[i].end, end);
    final cmdAt = seg.indexOf('请按成员的近期工作逐一提交');
    if (cmdAt >= 0) seg = seg.substring(0, cmdAt);
    if (members.length > 1 && seg.trim().isEmpty) continue;
    final none = seg.contains('上次评价后没有新增或更新的任务');
    final int tasks;
    if (none) {
      tasks = 0;
    } else {
      // 後端每項任務固定寫「- 編號 標題：狀態；送达 …」（reviews.rs:439），直接數「；送达 」即可相容所有狀態（含「等待用户批准」）
      // 與含分號的任務標題，並排除成員多行或單行結論內的「- 」清單；僅在手造無「；送达 」測試字串時退回數行首「- 」。
      final byDelivered = RegExp(r'(?:^|\n|\s)-\s+[A-Za-z0-9_.-]+\s+(?:(?!；送达\s)[^\n])*?[：:][^;\n；]*；送达\s')
          .allMatches(seg)
          .length;
      if (byDelivered > 0) {
        tasks = byDelivered;
      } else if (seg.contains('\n')) {
        tasks = RegExp(r'(?:^|\n)- (?=\S)').allMatches(seg).length;
      } else {
        tasks = RegExp(r'(?:^|\s)- (?=\S)').allMatches(seg).length;
      }
    }
    final nameStart = members[i].start + members[i].group(1)!.length;
    final nameEnd = nameStart + members[i].group(2)!.length;
    items.add(
      TeamNoticeItem(
        kind: 'review',
        member: foldedText.sliceOrigin(nameStart, nameEnd),
        sessionId: members[i].group(4),
        result: '请统筹评价',
        detail: none ? '上次评价后没有新的任务' : '$tasks 项任务',
        tone: TeamNoticeTone.review,
      ),
    );
  }
  return items;
}

final _watchdogTaskReason = RegExp(r'^(任务\s+([A-Za-z0-9_.-]+))(?:「(.+?)」)?((?:[：:]\s*|\s+))(.*)$');

/// 看守通知（「【团队看守】」「【Tap-Code 团队看守】」）裡列出的每一條需要關注的任務（繁簡一致，保留原文）。
List<String> _watchdogLines(String text, {FoldedTeamText? folded, bool fromSection = false}) {
  final foldedText = folded ?? FoldedTeamText(text);
  int restStart;
  if (fromSection) {
    final m = _leadingBracketHeader.firstMatch(foldedText.text);
    restStart = m == null ? 0 : m.end;
  } else {
    final hit = _anyHeadAt(foldedText.text, const [teamWatchdogHead, teamPlainWatchdogHead]);
    if (hit == null) return const [];
    restStart = hit.at + hit.length;
  }
  var restEnd = foldedText.text.length;
  final cut = foldedText.text.lastIndexOf('查看任务：');
  if (cut >= restStart) restEnd = cut;
  final origRest = foldedText.sliceOrigin(restStart, restEnd);
  if (origRest.contains('\n')) {
    return [
      for (final raw in origRest.split('\n'))
        if (raw.trimLeft().startsWith('- ')) raw.trimLeft().substring(2).trim(),
    ].where((line) => line.isNotEmpty).toList();
  }
  var foldedRest = foldedText.text.substring(restStart, restEnd);
  var baseOffset = restStart;
  final introMatch = RegExp(r'人工重送或转派。').firstMatch(foldedRest);
  if (introMatch != null) {
    baseOffset += introMatch.end;
    foldedRest = foldedRest.substring(introMatch.end);
  }
  final matches = RegExp(r'(?:^|\s)- (?=(?:仍需关注：)?(?:任务\s|「|成员「|\S))').allMatches(foldedRest).toList();
  return [
    for (var i = 0; i < matches.length; i++)
      foldedText
          .sliceOrigin(
            baseOffset + matches[i].end,
            i + 1 < matches.length ? baseOffset + matches[i + 1].start : restEnd,
          )
          .trim(),
  ].where((line) => line.isNotEmpty).toList();
}

List<TeamNoticeItem> _watchdogItems(
  String text,
  List<Map> entries, {
  FoldedTeamText? folded,
  bool fromSection = false,
}) {
  final lines = _watchdogLines(text, folded: folded, fromSection: fromSection);
  final count = math.max(lines.length, entries.length);
  final items = <TeamNoticeItem>[];
  for (var i = 0; i < count; i++) {
    final line = i < lines.length ? lines[i] : '';
    final foldedLine = FoldedTeamText(line);
    final entry = i < entries.length ? entries[i] : null;
    final hasEscalatedPrefix = foldedLine.text.startsWith('仍需关注：');
    final escalated = entry?['escalated'] == true || hasEscalatedPrefix;
    final entryDetail = (entry?['detail'] as String?)?.trim();
    final body = (entryDetail != null && entryDetail.isNotEmpty)
        ? entryDetail
        : (hasEscalatedPrefix ? foldedLine.sliceOrigin('仍需关注：'.length).trim() : line);
    final foldedBody = FoldedTeamText(body);
    final taskMatch = _watchdogTaskReason.firstMatch(foldedBody.text);
    final memberMatch = _quoted.firstMatch(body);
    String? taskTitle;
    String? detail;
    if (taskMatch != null) {
      final titleText = taskMatch.group(3);
      if (titleText != null) {
        final titleStart = taskMatch.group(1)!.length + 1; // 跳過「
        taskTitle = foldedBody.sliceOrigin(titleStart, titleStart + titleText.length);
      }
      final reasonStart =
          taskMatch.group(1)!.length + (titleText != null ? titleText.length + 2 : 0) + taskMatch.group(4)!.length;
      detail = foldedBody.sliceOrigin(reasonStart).trim();
    } else {
      detail = body;
    }
    items.add(
      TeamNoticeItem(
        kind: 'watchdog',
        member: entry?['member'] as String? ?? (taskMatch == null ? (memberMatch?.group(1) ?? '') : ''),
        sessionId: entry?['sessionId'] as String?,
        taskId: entry?['taskId'] as String?,
        taskCode: entry?['taskCode'] as String? ?? taskMatch?.group(2),
        taskTitle: taskTitle,
        result: escalated ? '仍需关注' : '需要关注',
        detail: detail.isEmpty ? null : detail,
        tone: TeamNoticeTone.failed,
      ),
    );
  }
  return items;
}

/// 通知那一段裡編號的每一條（「1. 」「2. 」依序），去掉驗收用的命令。結尾的「接下来：」「（另有 …）」照最後一次出現的
/// 算（成員的結論裡也可能寫「接下来：」）；原文有換行時只認行首的編號，換行在紀錄裡變成空白時才照空白後面的編號。
/// 編號後面還要接著後端每一條的開頭寫法（`notice.rs` 的 `entry_text`：「「成员」…」「成员「…」…」「[验证结果]」「用户…」，
/// ）：角色說明的內容、結論裡的「1. 2.」清單都不會拆成多的一條。
List<String> _noticeLines(String text, {FoldedTeamText? folded, bool fromSection = false}) {
  final foldedText = folded ?? FoldedTeamText(text);
  final at = fromSection ? 0 : _noticeAt(foldedText.text);
  if (at < 0) return const [];
  var restEnd = foldedText.text.length;
  for (final end in const ['接下来：', '（另有 ']) {
    final cut = foldedText.text.lastIndexOf(end, restEnd);
    if (cut >= at) restEnd = cut;
  }
  final foldedRest = foldedText.text.substring(at, restEnd);
  final lead = foldedRest.contains('\n') ? '\\n' : '(?:^|\\s)';
  final starts = <(int, int)>[];
  var from = 0;
  while (true) {
    final match = RegExp('$lead${starts.length + 1}\\. (?=「|成员「|\\[验证结果\\]|用户)').firstMatch(foldedRest.substring(from));
    if (match == null) break;
    starts.add((from + match.start, from + match.end));
    from += match.end;
  }
  return [
    for (var i = 0; i < starts.length; i++)
      () {
        final segStart = at + starts[i].$2;
        final segEnd = i + 1 < starts.length ? at + starts[i + 1].$1 : restEnd;
        final cmdAt = foldedText.text.indexOf('验收通过：', segStart);
        final clippedEnd = cmdAt >= segStart && cmdAt < segEnd ? cmdAt : segEnd;
        return foldedText.sliceOrigin(segStart, clippedEnd).trim();
      }(),
  ];
}

final _quoted = RegExp('「(.+?)」');
final _taskLabel = RegExp('(任务 ([A-Za-z0-9_.-]+))(?:「(.+?)」)?');

/// 剝除新格式通知編號項下每行前方的 3 格共同縮排（無 `entries[].detail` 時退回從原文擷取結論用）。
String? _unindentNoticeBlock(String? block) {
  if (block == null || block.isEmpty) return null;
  final lines = block.split('\n');
  if (lines.length <= 1) return block.trim();
  return [for (final line in lines) line.startsWith('   ') ? line.substring(3) : line].join('\n').trim();
}

/// 一條進展：種類與摘錄優先照事件 `entries[]`（含 `detail`、`taskTitle`），沒有時照原文的字認（繁簡一致，保留原文摘錄）。
TeamNoticeItem _noticeItem(
  String line,
  Map? entry, {
  Duration? utcOffset,
  DateTime? nowLocal,
  bool fromSection = false,
}) {
  final foldedLine = FoldedTeamText(line);
  final kind = entry?['kind'] as String? ?? _guessKind(foldedLine.text);
  final task = _taskLabel.firstMatch(foldedLine.text);
  String? parsedTaskTitle;
  if (task != null && task.group(3) != null) {
    final titleStart = task.start + task.group(1)!.length + 1; // 跳過「
    parsedTaskTitle = foldedLine.sliceOrigin(titleStart, titleStart + task.group(3)!.length);
  }
  final member = entry?['member'] as String? ?? _quoted.firstMatch(line)?.group(1) ?? '';
  final entryTitle = (entry?['taskTitle'] as String?)?.trim();
  final entryDetail = (entry?['detail'] as String?)?.trim();
  final hasEntryDetail = entryDetail != null && entryDetail.isNotEmpty;
  String? after(String mark) {
    final at = foldedLine.text.indexOf(mark);
    if (at < 0) return null;
    final text = _unindentNoticeBlock(foldedLine.sliceOrigin(at + mark.length));
    return text == null || text.isEmpty ? null : text;
  }

  TeamNoticeItem make(String result, TeamNoticeTone tone, {String? detail}) => TeamNoticeItem(
    kind: kind,
    member: member,
    sessionId: entry?['sessionId'] as String?,
    taskId: entry?['taskId'] as String?,
    taskCode: entry?['taskCode'] as String? ?? task?.group(2),
    taskTitle: (entryTitle != null && entryTitle.isNotEmpty) ? entryTitle : parsedTaskTitle,
    result: result,
    tone: tone,
    detail: detail,
  );

  switch (kind) {
    case 'turn':
      return make('完成一轮工作', TeamNoticeTone.done, detail: hasEntryDetail ? entryDetail : after('结论：'));
    case 'verify':
      final verifySource =
          hasEntryDetail &&
              !foldedLine.text.contains('[验证结果]') &&
              !(fromSection ? _verifyLineFromSection : _verifyLine).hasMatch(foldedLine.text)
          ? '[验证结果] $entryDetail'
          : (line.isNotEmpty ? line : (hasEntryDetail ? '[验证结果] $entryDetail' : ''));
      final verify = _parseVerifyLine(verifySource, fromSection: fromSection);
      if (verify == null) return make(line.isEmpty ? '验证结束' : line, TeamNoticeTone.info);
      final status = verify.status;
      return make('验证$status', switch (status) {
        '通过' => TeamNoticeTone.passed,
        '失败' => TeamNoticeTone.failed,
        _ => TeamNoticeTone.stopped,
      }, detail: [verify.name, ?verify.duration].join(' · '));
    case 'blocked':
      return make('报告受阻', TeamNoticeTone.failed, detail: hasEntryDetail ? entryDetail : after('受阻：'));
    case 'ended':
      return make('会话已结束，任务已暂停', TeamNoticeTone.failed);
    case 'denied':
      return make('权限请求被拒绝，任务已暂停', TeamNoticeTone.failed);
    case 'deleted':
      return make('会话已删除，任务已暂停', TeamNoticeTone.failed);
    case 'stopped':
      return make('已停止，任务已暂停', TeamNoticeTone.stopped);
    case 'cancelled':
      return make('已取消，不再处理', TeamNoticeTone.stopped);
    case 'quota_exhausted':
      return make('额度已用完', TeamNoticeTone.failed);
    case 'quota_reset':
      return make('额度已重置', TeamNoticeTone.info);
    case 'role_updated':
      return make('角色说明已更新', TeamNoticeTone.info, detail: hasEntryDetail ? entryDetail : after('角色说明已更新'));
    // 改名（後端 `Notice::renamed`）：卡片的名稱已是新名稱，說明寫原名稱（條目的 detail），不重複寫新名稱。
    case 'renamed':
      return make('已更名', TeamNoticeTone.info, detail: hasEntryDetail ? '原名称：$entryDetail' : null);
    // 休假（後端 `Notice::vacation`）：「成员「X」休假中…。以下已排队任务已搁置…」「成员「X」已销假（…），…」。
    case 'vacation_started':
      return make(
        '开始休假',
        TeamNoticeTone.away,
        detail: _vacationDetail(line, '开始休假', utcOffset: utcOffset, nowLocal: nowLocal),
      );
    case 'vacation_ended':
      return make(
        '已销假',
        TeamNoticeTone.back,
        detail: _vacationDetail(line, '已销假', utcOffset: utcOffset, nowLocal: nowLocal),
      );
  }
  return make(line.isEmpty ? '有新的进展' : line, TeamNoticeTone.info);
}

final _vacationStarted = RegExp('^成员「[^」]+」休假中');
final _vacationEnded = RegExp('^成员「[^」]+」已销假');

/// 後端寫的回歸時間（`format_utc_iso`：「2026-12-05T10:00:00Z」）。
final _utcIso = RegExp(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z');

/// 休假那一行成員名稱之後的說明（預計何時銷假、搁置或恢復的任務），去掉開頭的「成员「X」」與結果本身；回歸時間照本機時區
/// 寫（跟成員面板同一種寫法：「今天 18:00」「12-05 18:00」）。
String? _vacationDetail(String line, String result, {Duration? utcOffset, DateTime? nowLocal}) {
  final folded = FoldedTeamText(line);
  final headMatch = RegExp('^(?:成员)?「.+?」').firstMatch(folded.text);
  var rest = (headMatch != null ? folded.sliceOrigin(headMatch.end) : line).trim();
  final foldedRest = FoldedTeamText(rest);
  if (foldedRest.text.startsWith(result)) {
    rest = foldedRest.sliceOrigin(result.length);
  }
  rest = rest.replaceFirst(RegExp(r'^[，。、\s]+'), '').trim();
  rest = rest.replaceAllMapped(_utcIso, (match) {
    final at = DateTime.tryParse(match.group(0)!);
    return at == null
        ? match.group(0)!
        : formatVacationReturnTime(at.millisecondsSinceEpoch, nowLocal: nowLocal, utcOffset: utcOffset);
  });
  return rest.isEmpty ? null : rest;
}

/// 沒有事件時照已折疊的原文認種類（後端 `entry_text` 的寫法）。
String _guessKind(String foldedLine) => switch (foldedLine) {
  // 休假只認後端的寫法開頭（`teams.rs` 的 `Notice::vacation`：「成员「X」休假中…」「成员「X」已销假…」），排第一：這一行後面
  // 列出擱置的任務標題（`paused_tasks_text`），標題寫到「受阻」「已取消」「的一轮工作」時不能被後面的判斷認走。行首的
  // 寫法其他種類都沒有，任務標題裡寫到「休假」的一輪工作也不會被認成休假。
  _ when _vacationStarted.hasMatch(foldedLine) => 'vacation_started',
  _ when _vacationEnded.hasMatch(foldedLine) => 'vacation_ended',
  // 彙總的驗證結果整條以「[验证结果]」開頭；結論裡寫到驗證結果的一輪工作不算。
  _ when foldedLine.startsWith('[验证结果]') => 'verify',
  _ when foldedLine.contains('的一轮工作') => 'turn',
  _ when foldedLine.contains('角色说明已更新') => 'role_updated',
  _ when foldedLine.contains('受阻') => 'blocked',
  _ when foldedLine.contains('会话已结束') => 'ended',
  _ when foldedLine.contains('权限请求') => 'denied',
  _ when foldedLine.contains('会话已删除') => 'deleted',
  _ when foldedLine.contains('已停止') => 'stopped',
  _ when foldedLine.contains('已取消') => 'cancelled',
  _ when foldedLine.contains('额度已用完') => 'quota_exhausted',
  _ when foldedLine.contains('额度已重置') => 'quota_reset',
  _ => '',
};

// ── 上傳的檔案 ──

/// 一個上傳的檔案：相對專案目錄的路徑（`.tap-code/uploads/…`）與絕對路徑。
typedef TeamUpload = ({String relative, String absolute});

/// 照收件人改寫草稿裡的上傳引用：工作樹成員讀不到專案根目錄的相對路徑，寫絕對路徑；其他照相對路徑。寫法照收件人的 CLI
/// （Claude Code 是 `@路徑`）。草稿裡的引用可能是任何一種寫法（上傳時的收件人不同），都換成這一種。
String retargetUploads(String text, List<TeamUpload> uploads, {required String agent, required bool worktree}) {
  if (uploads.isEmpty || text.isEmpty) return text;
  final ref = cliOf(agent)?.fileRef ?? (String path) => path;
  final forms = <String, TeamUpload>{
    for (final upload in uploads) ...{upload.absolute: upload, upload.relative: upload},
  }..removeWhere((form, _) => form.isEmpty);
  if (forms.isEmpty) return text;
  // 長的先比：絕對路徑的結尾就是相對路徑，先認絕對的。
  final alternatives = forms.keys.toList()..sort((a, b) => b.length - a.length);
  final pattern = RegExp('(?<![\\w./@-])@?(?:${alternatives.map(RegExp.escape).join('|')})(?![\\w-]|\\.\\w)');
  return text.replaceAllMapped(pattern, (match) {
    final raw = match.group(0)!;
    final upload = forms[raw.startsWith('@') ? raw.substring(1) : raw]!;
    return ref(worktree ? upload.absolute : upload.relative);
  });
}

/// 判斷點擊通知原文中的檔案路徑 [path] 時應交由哪一位成員會話解析相對路徑（支援獨立工作樹）：
/// - 絕對路徑（`/`、`~/`、`file://` 開頭）無須依賴工作目錄，回傳 null；
/// - 卡片進展列僅指向唯一一位非統籌成員時，直接回傳該成員會話 ID；
/// - 卡片含多位成員時，比對各成員在原文中的段落（進展通知各編號項、評價請求各成員區段），
///   若僅唯一一位成員的段落出現該路徑，回傳該成員會話 ID；無法唯一判斷時回傳 null（維持現狀以統籌目錄開啟）。
String? resolveNoticeFileSessionId(
  String path, {
  required String text,
  required List<TeamNoticeItem> items,
  TeamSummary? summary,
}) {
  final raw = path.trim();
  if (raw.isEmpty || isAbsolutePath(raw) || isHomeRelativePath(raw) || raw.startsWith('file://')) {
    return null;
  }
  final cleanPath = raw.replaceFirst(RegExp(r'(?::\d+(?:-\d+)?|#L\d+(?:-L?\d+)?)$'), '');
  String? sidFor({String? sessionId, String memberName = ''}) {
    final direct = (sessionId ?? '').trim();
    if (direct.isNotEmpty) {
      return (summary?.isLeadershipSession(direct) ?? false) ? null : direct;
    }
    if (memberName.isEmpty || summary == null) return null;
    final exact = <String>{
      for (final m in summary.regularMembers)
        if (m.displayName == memberName &&
            m.sessionId.trim().isNotEmpty &&
            !summary.isLeadershipSession(m.sessionId.trim()))
          m.sessionId.trim(),
    };
    if (exact.isNotEmpty) return exact.length == 1 ? exact.first : null;
    final folded = foldTeamZh(memberName);
    final equiv = <String>{
      for (final m in summary.regularMembers)
        if (m.displayName.isNotEmpty &&
            foldTeamZh(m.displayName) == folded &&
            m.sessionId.trim().isNotEmpty &&
            !summary.isLeadershipSession(m.sessionId.trim()))
          m.sessionId.trim(),
    };
    return equiv.length == 1 ? equiv.first : null;
  }

  String? resolveLineMemberSid(String memberName) {
    if (memberName.isEmpty) return null;
    final exactSids = <String>{
      for (final item in items)
        if (item.member == memberName) ?sidFor(sessionId: item.sessionId, memberName: item.member),
    };
    if (exactSids.isEmpty && summary != null) {
      for (final m in summary.regularMembers) {
        if (m.displayName == memberName) {
          final sid = sidFor(sessionId: m.sessionId);
          if (sid != null) exactSids.add(sid);
        }
      }
    }
    if (exactSids.isNotEmpty) return exactSids.length == 1 ? exactSids.first : null;

    final folded = foldTeamZh(memberName);
    final equivSids = <String>{
      for (final item in items)
        if (item.member.isNotEmpty && foldTeamZh(item.member) == folded)
          ?sidFor(sessionId: item.sessionId, memberName: item.member),
      if (summary != null)
        for (final m in summary.regularMembers)
          if (m.displayName.isNotEmpty && foldTeamZh(m.displayName) == folded) ?sidFor(sessionId: m.sessionId),
    };
    return equivSids.length == 1 ? equivSids.first : null;
  }

  final candidateSids = <String>{for (final item in items) ?sidFor(sessionId: item.sessionId, memberName: item.member)};
  if (candidateSids.isEmpty) return null;
  if (candidateSids.length == 1) return candidateSids.first;

  bool mentionsPath(String segment) => segment.contains(raw) || (cleanPath.isNotEmpty && segment.contains(cleanPath));

  // 多位成員的評價請求：比對每位成員區段是否唯一提及該路徑。
  final foldedText = FoldedTeamText(text);
  if (_reviewRequest.hasMatch(foldedText.text)) {
    final matched = <String>{};
    final members = _reviewMembers.allMatches(foldedText.text).toList();
    for (var i = 0; i < members.length; i++) {
      final end = i + 1 < members.length ? members[i + 1].start : foldedText.text.length;
      final seg = foldedText.sliceOrigin(members[i].end, end);
      if (!mentionsPath(seg)) continue;
      final nameStart = members[i].start + members[i].group(1)!.length;
      final nameEnd = nameStart + members[i].group(2)!.length;
      final sid = sidFor(sessionId: members[i].group(4), memberName: foldedText.sliceOrigin(nameStart, nameEnd));
      if (sid != null) matched.add(sid);
    }
    return matched.length == 1 ? matched.first : null;
  }

  // 多位成員的進展通知：比對各編號進展文字是否唯一提及該路徑（先精確比對成員名，僅在唯一候選時採用繁簡等價）。
  final lines = _noticeLines(text, folded: foldedText);
  if (lines.isNotEmpty) {
    final matched = <String>{};
    var ambiguous = false;
    for (final line in lines) {
      if (!mentionsPath(line)) continue;
      final memberName = _quoted.firstMatch(line)?.group(1) ?? '';
      if (memberName.isEmpty) continue;
      final sid = resolveLineMemberSid(memberName);
      if (sid == null) {
        ambiguous = true;
        break;
      }
      matched.add(sid);
    }
    if (!ambiguous && matched.length == 1) return matched.first;
  }

  return null;
}

// ── 團隊會話歸屬識別（側欄隔離專案資料夾、歷史對話與搜尋標示團隊）──

/// 會話所屬的團隊與成員資訊。
///
/// 新版後端（`capabilities.sessionTeam == true`）在會話、歷史與搜尋紀錄本身附帶 `teamId`、`teamName`、`memberName`，
/// 即使首屏 `/teams` 尚未返回或請求失敗，仍可直接由欄位建立本結構以排除團隊會話並標示標籤；`/teams` 已載入時一併關聯 [team] 與 [member]。
class TeamSessionInfo {
  TeamSessionInfo({this.team, String? teamId, String? teamName, this.member, this.memberName, String? server})
    : teamId = team != null ? team.id : (teamId ?? ''),
      teamName = team != null ? team.name : (teamName ?? ''),
      server = team != null ? team.server : server;

  final TeamSummary? team;

  /// 所屬團隊 ID（優先取 [team.id]，未載入團隊清單時取會話／紀錄上的 `teamId`）。
  final String teamId;

  /// 所屬團隊名稱（優先取 [team.name]，未載入團隊清單時取會話／紀錄上的 `teamName`）。
  final String teamName;

  /// 所屬伺服器識別（本機為 null）。
  final String? server;

  final TeamMember? member;
  final String? memberName;

  /// 成員顯示名稱（優先取 [member.displayName]，其次 [memberName]）。
  String get resolvedMemberName {
    final name = (member?.displayName ?? memberName ?? '').trim();
    return name;
  }

  /// 介面標籤文字：有成員名稱時寫「团队名 · 成员名」，無成員名稱時寫「团队名」。
  String get label {
    final base = teamName.trim();
    final name = resolvedMemberName;
    if (base.isEmpty) return name;
    return name.isNotEmpty ? '$base · $name' : base;
  }
}

bool _isRealSessionId(String? id) => id != null && id.isNotEmpty && !id.startsWith('pending:');

/// 合併同一會話來自 `/teams` 清單與會話自身欄位的歸屬資訊：
/// - 若任一側帶有已載入的完整 [TeamSummary]（`team`），一律優先採用該 `TeamSummary` 的 `id`、`name` 與 `server`；
/// - 成員資訊優先取已載入的 [TeamMember]，其次取先登記的非空成員名稱，未載入時由另一側欄位補齊。
TeamSessionInfo mergeTeamSessionInfo(TeamSessionInfo existing, TeamSessionInfo incoming) {
  final resolvedTeam = existing.team ?? incoming.team;
  final resolvedMember = existing.member ?? incoming.member;
  final resolvedServer = existing.team != null
      ? existing.server
      : (incoming.team != null ? incoming.server : (existing.server ?? incoming.server));
  return TeamSessionInfo(
    team: resolvedTeam,
    teamId: resolvedTeam != null ? resolvedTeam.id : (incoming.teamId.isNotEmpty ? incoming.teamId : existing.teamId),
    teamName: resolvedTeam != null
        ? resolvedTeam.name
        : (incoming.teamName.isNotEmpty ? incoming.teamName : existing.teamName),
    member: resolvedMember,
    memberName: existing.resolvedMemberName.isNotEmpty ? existing.memberName : incoming.memberName,
    server: resolvedServer,
  );
}

/// 建立「會話 ID → 團隊歸屬」嚴格索引（用於從側欄專案資料夾與一般會話清單排除團隊會話）。
///
/// 判斷依據（結構化歸屬，不靠名稱或 `agentSessionId` 傳遞，避免誤判一般會話）：
/// 1. 會話本身帶有 `teamId`（新版後端持久化欄位）：直接納入索引，無須等待 `/teams` 返回；若對應團隊已載入則一併關聯 `TeamSummary`。
/// 2. 團隊清單種子（相容舊後端並補充完整團隊物件）：團隊摘要 `members` 中所有真實 `sessionId`（含一般成員、已結束／休眠、休假中原統籌、
///    當值臨時統籌與已封存卸任臨時統籌），以及統籌席位欄位（`primaryLeaderSessionId`、`effectiveLeaderSessionId`、`actingLeader.sessionId`、`leaderVacation.deputySessionId`）。
/// 3. 沿同伺服器 `replaces` 單向往回走祖先（`seed.replaces` → 更早祖先），但不從祖先再往下擴散到其他分支。
/// 4. 沿同伺服器 `replaces` 單向往後走接替者（僅從 `/teams` 現任席位種子往後走，避免從歷史祖先誤擴散到旁支一般會話）。
Map<String, TeamSessionInfo> teamSessionIndex(List<Session> sessions, List<TeamSummary> teams) {
  if (teams.isEmpty && !sessions.any((s) => (s.teamId ?? '').isNotEmpty)) return const {};
  void register(Map<String, TeamSessionInfo> target, String? sessionId, TeamSessionInfo info) {
    if (!_isRealSessionId(sessionId)) return;
    final id = sessionId!;
    final existing = target[id];
    target[id] = existing == null ? info : mergeTeamSessionInfo(existing, info);
  }

  final teamsByKey = <(String?, String), TeamSummary>{for (final team in teams) (team.server, team.id): team};

  // 現任席位種子（僅來自 /teams 清單）：可往回推祖先，亦可往後推現任席位的直接接替者（相容舊後端）。
  final teamSeeds = <String, TeamSessionInfo>{};
  for (final team in teams) {
    for (final member in team.members) {
      register(teamSeeds, member.sessionId, TeamSessionInfo(team: team, member: member));
    }
    if (team.actingLeader case final acting?) {
      register(teamSeeds, acting.sessionId, TeamSessionInfo(team: team, memberName: acting.displayName));
    }
    register(teamSeeds, team.primaryLeaderSessionId, TeamSessionInfo(team: team));
    register(teamSeeds, team.effectiveLeaderSessionId, TeamSessionInfo(team: team));
    register(teamSeeds, team.leaderVacation?.deputySessionId, TeamSessionInfo(team: team));
  }

  final index = Map<String, TeamSessionInfo>.of(teamSeeds);

  // 會話自帶的持久化團隊欄位（新版後端）：直接寫入索引並可往回補祖先，但不作為往後擴散種子，
  // 避免從已被接替的歷史祖先擴散到不帶 teamId 的旁支一般會話。
  final fieldEntries = <String, TeamSessionInfo>{};
  for (final session in sessions) {
    final tid = session.teamId;
    if (tid == null || tid.isEmpty) continue;
    final matchedTeam = teamsByKey[(session.server, tid)];
    final matchedMember = matchedTeam?.members.where((m) => m.sessionId == session.id).firstOrNull;
    final info = TeamSessionInfo(
      team: matchedTeam,
      teamId: tid,
      teamName: session.teamName,
      member: matchedMember,
      memberName: session.memberName,
      server: session.server,
    );
    register(fieldEntries, session.id, info);
    register(index, session.id, info);
  }

  if (index.isEmpty || sessions.isEmpty) return index;

  final byId = <String, Session>{for (final session in sessions) session.id: session};
  final children = <String, List<Session>>{};
  for (final session in sessions) {
    final replaces = session.replaces;
    if (!_isRealSessionId(replaces)) continue;
    final parent = byId[replaces!];
    if (parent != null && parent.server != session.server) continue;
    (children[replaces] ??= <Session>[]).add(session);
  }

  // 方向一：從現任席位種子與帶團隊欄位的會話單向往回走祖先，絕不從祖先擴散到其他旁支。
  for (final source in [teamSeeds, fieldEntries]) {
    for (final MapEntry(key: seedId, value: info) in source.entries) {
      final visited = <String>{seedId};
      var current = byId[seedId];
      while (current != null) {
        final parentId = current.replaces;
        if (!_isRealSessionId(parentId) || !visited.add(parentId!)) break;
        final parent = byId[parentId];
        if (parent != null && parent.server != info.server) break;
        register(index, parentId, info);
        current = parent;
      }
    }
  }

  // 方向二：僅從現任席位種子單向往後走接替者（僅限現任種子或其後代，不含歷史祖先的旁支）。
  for (final MapEntry(key: seedId, value: info) in teamSeeds.entries) {
    final visited = <String>{seedId};
    final queue = Queue<String>()..add(seedId);
    while (queue.isNotEmpty) {
      final currentId = queue.removeFirst();
      final nextList = children[currentId];
      if (nextList == null) continue;
      for (final child in nextList) {
        if (child.server != info.server) continue;
        if (!visited.add(child.id)) continue;
        register(index, child.id, info);
        queue.add(child.id);
      }
    }
  }

  return index;
}

/// 屬於任何團隊的會話 ID 集合（嚴格單向血緣）。
Set<String> teamSessionIds(List<Session> sessions, List<TeamSummary> teams) =>
    teamSessionIndex(sessions, teams).keys.toSet();

/// 依已計算好的 [index] 從會話清單排除團隊會話（呼叫端應先執行 `visibleSessions`／`hiddenSessions` 再呼叫本函式）。
List<Session> excludeTeamSessions(List<Session> list, Map<String, TeamSessionInfo> index) {
  if (index.isEmpty || list.isEmpty) return list;
  return [
    for (final session in list)
      if (!index.containsKey(session.id)) session,
  ];
}

/// 依歷史對話或搜尋結果自帶的團隊欄位或 `tapSessionId`／`agentSessionId` 查詢所屬團隊與成員資訊（僅用於標籤標示，不用於側欄排除）。
///
/// [server] 預設為 null（代表本機伺服器，精準比對 `session.server == server`）；若需跨伺服器查閱才傳 [anyServer]: true。
TeamSessionInfo? teamInfoForRecord({
  String? tapSessionId,
  String? agentSessionId,
  String? agent,
  String? teamId,
  String? teamName,
  String? memberName,
  String? server,
  bool anyServer = false,
  required List<Session> sessions,
  required List<TeamSummary> teams,
  Map<String, TeamSessionInfo>? index,
}) {
  final map = index ?? teamSessionIndex(sessions, teams);
  if (map.isNotEmpty) {
    if (_isRealSessionId(tapSessionId)) {
      final direct = map[tapSessionId!];
      if (direct != null && (anyServer || direct.server == server)) {
        if (direct.resolvedMemberName.isEmpty && (memberName?.trim().isNotEmpty ?? false)) {
          return TeamSessionInfo(
            team: direct.team,
            teamId: direct.teamId,
            teamName: direct.teamName,
            member: direct.member,
            memberName: memberName,
            server: direct.server,
          );
        }
        return direct;
      }
    }
    if (agentSessionId != null && agentSessionId.isNotEmpty) {
      for (final session in sessions) {
        if (session.agentSessionId != agentSessionId) continue;
        if (agent != null && agent.isNotEmpty && session.agent != agent) continue;
        if (!anyServer && session.server != server) continue;
        final matched = map[session.id];
        if (matched != null) return matched;
      }
    }
  }
  final tid = teamId?.trim() ?? '';
  final tname = teamName?.trim() ?? '';
  if (tid.isNotEmpty || tname.isNotEmpty) {
    final matchedTeam = tid.isEmpty
        ? null
        : teams.where((team) => team.id == tid && (anyServer || team.server == server)).firstOrNull;
    if (matchedTeam != null || tname.isNotEmpty) {
      return TeamSessionInfo(
        team: matchedTeam,
        teamId: tid.isEmpty ? null : tid,
        teamName: tname.isEmpty ? null : tname,
        memberName: memberName,
        server: server,
      );
    }
  }
  return null;
}

/// `/teams` 尚未返回或讀取失敗時，由可見團隊會話自帶的 `teamId`、`teamName`、`memberName` 組裝的簡易團隊分組。
class FallbackTeamGroup {
  const FallbackTeamGroup({
    required this.teamId,
    required this.teamName,
    required this.server,
    required this.sessions,
    required this.waitingCount,
    required this.activeCount,
  });

  final String teamId;
  final String teamName;
  final String? server;
  final List<Session> sessions;
  final int waitingCount;
  final int activeCount;

  /// 點擊團隊標題列或收起側欄團隊圖示時預設開啟的代表會話（按穩定成員順序優先取執行中的第一筆）。
  Session get primarySession => sessions.where((s) => s.running).firstOrNull ?? sessions.first;

  /// 代表這個簡易團隊所屬的專案 ID（優先取代表會話，為空時往後找第一個非空值）。
  String get projectId {
    final primary = primarySession.projectId.trim();
    if (primary.isNotEmpty) return primary;
    for (final session in sessions) {
      final id = session.projectId.trim();
      if (id.isNotEmpty) return id;
    }
    return '';
  }

  /// 側欄簡易團隊副標題摘要（簡體中文平實書面語）。
  String get summaryText {
    final total = '${sessions.length} 个会话';
    if (waitingCount > 0) return '$waitingCount 项待批 · $total';
    if (activeCount > 0) return '$total · $activeCount 活跃';
    return total;
  }
}

bool _isSessionWaitingApproval(Session session) =>
    session.running && (session.approval != null || session.cli?.state == 'waiting');

bool _isSessionWorkingOrWaiting(Session session) =>
    session.running && (session.approval != null || session.cli?.state == 'waiting' || session.cli?.state == 'busy');

/// 為尚未在 [teams] 清單出現、但會話本身帶有 `teamId` 的可見團隊會話建立簡易團隊分組。
///
/// [visible] 應為已執行過 `visibleSessions(sessions, activeId)` 的可見清單（不含被接替舊輪與已隱藏會話）；
/// 當對應團隊的 `/teams` 資料到達後，該團隊即不再由此函式產出，側欄原地切換為完整團隊分組。
List<FallbackTeamGroup> fallbackTeamGroupsFromVisible(List<Session> visible, List<TeamSummary> teams) {
  if (visible.isEmpty) return const [];
  final loadedKeys = <(String?, String)>{for (final team in teams) (team.server, team.id)};
  final buckets = <(String?, String), List<Session>>{};
  final names = <(String?, String), String>{};

  for (final session in visible) {
    if (session.parent != null || session.aside) continue;
    final tid = session.teamId;
    if (tid == null || tid.isEmpty) continue;
    final key = (session.server, tid);
    if (loadedKeys.contains(key)) continue;
    (buckets[key] ??= <Session>[]).add(session);
    final tname = (session.teamName ?? '').trim();
    if (tname.isNotEmpty && !names.containsKey(key)) {
      names[key] = tname;
    }
  }

  if (buckets.isEmpty) return const [];

  final groups = <FallbackTeamGroup>[];
  for (final MapEntry(key: key, value: list) in buckets.entries) {
    final ordered = [...list]
      ..sort((a, b) {
        final nameA = (a.memberName ?? '').trim();
        final nameB = (b.memberName ?? '').trim();
        if (nameA.isNotEmpty != nameB.isNotEmpty) {
          return nameA.isNotEmpty ? -1 : 1;
        }
        final byName = nameA.compareTo(nameB);
        if (byName != 0) return byName;
        final byCreated = a.createdAt.compareTo(b.createdAt);
        if (byCreated != 0) return byCreated;
        return a.id.compareTo(b.id);
      });
    final waiting = ordered.where(_isSessionWaitingApproval).length;
    final active = ordered.where(_isSessionWorkingOrWaiting).length;
    groups.add(
      FallbackTeamGroup(
        teamId: key.$2,
        teamName: names[key] ?? '团队协作',
        server: key.$1,
        sessions: ordered,
        waitingCount: waiting,
        activeCount: active,
      ),
    );
  }
  return groups;
}

/// 從完整會話清單計算簡易團隊分組（先執行 `visibleSessions` 排除已隱藏與被接替舊輪）。
List<FallbackTeamGroup> fallbackTeamGroups(List<Session> sessions, List<TeamSummary> teams, {String? activeId}) {
  if (sessions.isEmpty) return const [];
  return fallbackTeamGroupsFromVisible(visibleSessions(sessions, activeId), teams);
}

/// 依團隊所屬的 [projectId] 與專案清單解析側欄顯示的工作資料夾名稱。
///
/// 與側欄「会话」分組一致，僅顯示專案名稱（不顯示完整路徑）；專案名稱為空時取路徑末段資料夾名。
/// 專案清單已載入但找不到對應專案時返回「项目已移除」；清單尚未載入或 [projectId] 為空時返回 null，避免誤判。
String? teamFolderDisplayName({
  required String projectId,
  required List<Project> projects,
  required bool projectsLoaded,
}) {
  final id = projectId.trim();
  if (id.isEmpty) return null;
  for (final project in projects) {
    if (project.id != id) continue;
    final name = project.name.trim();
    if (name.isNotEmpty) return name;
    final parts = project.path.split(RegExp(r'[/\\]')).where((part) => part.isNotEmpty).toList();
    return parts.isEmpty ? null : parts.last;
  }
  return projectsLoaded ? '项目已移除' : null;
}
