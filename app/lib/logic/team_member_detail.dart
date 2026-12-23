// 成員詳情與成員清單用的純函式：清單卡片上的模型與思考強度、改名的校驗（跟後端同一套規則）、評價的最新一則與歷史分頁。
import 'dart:math' as math;

import 'team.dart';

/// 成員清單卡片上的「Opus 5.5 · High」：模型、思考強度、快速模式（有才寫）；都沒有時是 null，不顯示。
String? teamMemberModelLine(TeamMemberMetrics metrics) {
  final parts = [
    if (metrics.model case final model? when model.trim().isNotEmpty) model.trim(),
    if (metrics.effort case final effort? when effort.trim().isNotEmpty) effort.trim(),
    if (metrics.fast && (metrics.model ?? '').trim().isNotEmpty) '快速',
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

/// 成員名稱可不可以改：臨時統籌（休假交接指定的「临时统筹」）與已封存的席位不能改，後端也會拒絕；原統籌與一般成員可以。
bool teamMemberRenamable(TeamMember member) =>
    !member.leadershipSeatArchived && !member.isDeputyLeader && member.role != 'acting_leader';

/// 統籌休假時臨時統籌席位的名稱：後端不讓新增成員與改名使用，頁面先擋。
const teamReservedMemberName = '临时统筹';

/// 成員名稱最多幾字（跟後端新增成員、改名的 `NAME_MAX_CHARS` 一樣）。
const teamMemberNameMax = 60;

/// 改名前先在頁面上檢查（後端照同一套規則再檢查一次）：去頭尾空白後不能是空的、不能超過 [teamMemberNameMax] 字、不能有
/// 換行，同團隊內不分大小寫不能跟其他成員重名（[others] 是其他成員的名稱）。沒問題時是 null。
String? teamMemberNameError(String raw, {Iterable<String> others = const []}) {
  if (raw.contains('\n') || raw.contains('\r')) return '名称不能包含换行';
  final name = raw.trim();
  if (name.isEmpty) return '请输入名称';
  if (name.runes.length > teamMemberNameMax) return '名称最多 $teamMemberNameMax 字';
  final key = name.toLowerCase();
  if (key == teamReservedMemberName) return '「$teamReservedMemberName」是统筹休假时使用的名称';
  if (others.any((other) => other.trim().toLowerCase() == key)) return '名称已被使用';
  return null;
}

/// 評價歷史每頁幾則。
const teamReviewPageSize = 5;

/// 評價分成最新一則與其餘的歷史，照後端的順序（寫入的先後，新的在前）：後端摘要的 `latestReview` 也是最後寫入的那一則，
/// 成員卡片與詳情寫的才是同一則。不照評價時間重排（補登的評價時間可能比較早，重排會跟卡片不一致）。
({TeamMemberReview? latest, List<TeamMemberReview> history}) teamReviewSplit(List<TeamMemberReview> reviews) {
  if (reviews.isEmpty) return (latest: null, history: const []);
  return (latest: reviews.first, history: reviews.sublist(1));
}

/// 歷史評價共幾頁（沒有時是 0）。
int teamReviewPageCount(int count, {int size = teamReviewPageSize}) => count <= 0 ? 0 : (count + size - 1) ~/ size;

/// 第 [page] 頁（從 0 起）的評價；頁碼超出範圍時夾到最後一頁或第一頁。
List<T> teamReviewPage<T>(List<T> items, int page, {int size = teamReviewPageSize}) {
  final pages = teamReviewPageCount(items.length, size: size);
  if (pages == 0) return const [];
  final at = page.clamp(0, pages - 1);
  return items.sublist(at * size, math.min(items.length, (at + 1) * size));
}

/// 唯一識別團隊成員／統籌席位且跨原地喚醒換號保持穩定的鍵值。
/// 後端所有統籌與歷史代理席位的 `sortOrder` 均為 `0`，因此統籌席位不得以 `sortOrder` 區分。
String teamMemberSeatKey(TeamMember member, {TeamSummary? summary}) {
  if (member.isPrimaryLeader) return 'primary';
  if (member.isDeputyLeader) return 'deputy';
  if (member.leadershipSeatArchived) {
    if (summary != null) {
      for (final seat in summary.reviewableLeaders) {
        if (seat.sessionId == member.sessionId && seat.termId != null && seat.termId!.isNotEmpty) {
          return 'archived:${seat.termId}';
        }
      }
      final idx = summary.archivedDeputyMembers.indexWhere((m) => m.sessionId == member.sessionId);
      if (idx >= 0) return 'archived-idx:$idx';
    }
    return 'archived:${member.sessionId}';
  }
  return 'member:${member.sortOrder}';
}

/// 依席位角色、會話 ID 與任期編號組合唯一鍵（避免同 `sessionId` 多任期撞鍵或誤匹配）。
String leaderReviewTargetKey({required String role, required String sessionId, String? termId}) =>
    '$role:$sessionId:${termId ?? ''}';

/// [TeamReviewableLeader] 的複合席位鍵。
String reviewableLeaderSeatKey(TeamReviewableLeader seat) =>
    leaderReviewTargetKey(role: seat.role, sessionId: seat.sessionId, termId: seat.termId);

/// 成員發起「评价统筹」時的預設選中對象：原統籌休假（或代理當值）期間預設選中當值中的臨時統籌；否則優先選當值統籌，再退回第一筆。
TeamReviewableLeader? defaultReviewableLeader(List<TeamReviewableLeader> leaders, TeamSummary? summary) {
  if (leaders.isEmpty) return null;
  final preferDeputy = summary?.leaderVacation != null || leaders.any((seat) => seat.isActing && seat.activeDuty);
  if (preferDeputy) {
    for (final seat in leaders) {
      if (seat.isActing && seat.activeDuty) return seat;
    }
  }
  for (final seat in leaders) {
    if (seat.activeDuty) return seat;
  }
  return leaders.first;
}

/// 可評價統籌席位的名稱與身份狀態（清楚區分原統籌與臨時統籌、當值中／休假中／已卸任）。
({String title, String? status}) reviewableLeaderOptionLabel(TeamReviewableLeader seat, {TeamSummary? summary}) {
  final name = seat.displayName.trim();
  if (seat.isPrimary) {
    final title = name.isEmpty || name == '统筹' ? '原统筹' : '原统筹 · $name';
    final vac = summary?.leaderVacation;
    final status = seat.activeDuty
        ? '当值中'
        : vac != null && vac.isActive
        ? '休假中'
        : vac != null && vac.isTransitioning
        ? '交接中'
        : null;
    return (title: title, status: status);
  }
  final title = name.isEmpty || name == '临时统筹' ? '临时统筹' : '临时统筹 · $name';
  final status = seat.activeDuty ? '当值中' : '已卸任';
  return (title: title, status: status);
}

String _leaderTargetLabel({required String role, required String name}) {
  final roleLabel = role == 'acting_leader' ? '临时统筹' : '原统筹';
  final trimmed = name.trim();
  if (trimmed.isEmpty || trimmed == roleLabel || (role == 'leader' && trimmed == '统筹')) {
    return roleLabel;
  }
  return '$roleLabel「$trimmed」';
}

/// 待決統籌評價請求的對象名稱文字（例如 `原统筹`、`原统筹「主统筹」` 或 `临时统筹`）。
String pendingLeaderReviewTargetText(TeamPendingLeaderReview item) =>
    _leaderTargetLabel(role: item.targetRole, name: item.targetName);

/// 可評價統籌席位的對象名稱文字（與 [pendingLeaderReviewTargetText] 共用同一套去重規則）。
String reviewableLeaderTargetText(TeamReviewableLeader target) =>
    _leaderTargetLabel(role: target.role, name: target.displayName);

/// 該成員是否已存在針對 [target]（精確比對 `sessionId + role + termId`）的待決評價請求。
bool hasPendingLeaderReviewFor(TeamMember member, TeamReviewableLeader target) => member.pendingLeaderReviews.any(
  (item) => item.targetSessionId == target.sessionId && item.targetRole == target.role && item.termId == target.termId,
);

/// 判斷目前是否禁止對此角色發起反思訪談（對照後端 `server/src/teams/reviews.rs` `interview_available`）：
/// 原統籌休假中或處於交接凍結期時回傳對應提示；允許發起時回傳 null。
String? reviewInterviewUnavailableReason(TeamMember member, TeamSummary? summary) {
  if (!member.isAnyLeadershipSeat || member.leadershipSeatArchived || summary == null) return null;
  final vac = summary.leaderVacation;
  if (vac == null) return null;
  if (member.isPrimaryLeader && vac.isActive) {
    return '原统筹休假中，请待销假回归后再发起反思访谈';
  }
  if (vac.isTransitioning && (member.isPrimaryLeader || member.sessionId == vac.deputySessionId)) {
    return '统筹交接中，请在交接结束后发起反思访谈';
  }
  return null;
}

/// 反思紀錄所關聯的評價分數摘要文字（例如 `关联评价：88 分、92 分`）。
String? interviewRelatedScoresText(TeamReviewInterview interview, List<TeamMemberReview> reviews) {
  if (interview.reviewIds.isEmpty) return null;
  final byId = <String, TeamMemberReview>{for (final review in reviews) review.id: review};
  final matched = <String>[];
  for (final id in interview.reviewIds) {
    final review = byId[id];
    if (review != null) matched.add(formatReviewScore(review.score));
  }
  if (matched.isEmpty) return '关联 ${interview.reviewIds.length} 则评价';
  if (matched.length < interview.reviewIds.length) {
    return '关联评价：${matched.join('、')}（共 ${interview.reviewIds.length} 则）';
  }
  return '关联评价：${matched.join('、')}';
}
