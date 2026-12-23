// 統籌對話頁的團隊工作膠囊：統籌這一輪停下而團隊仍有進行中工作或未合入批次時，
// 於工作膠囊位置自動顯示團隊活動與批次狀態。
// 這裡只放純函式：批次在哪一個階段、這批的驗證通過了幾項、膠囊寫什麼；畫法在 pages/team/team_pill.dart。
import 'dart:math' as math;

import 'team.dart';
import 'team_session.dart' show teamActiveCount;

/// 批次的階段（膠囊上寫的那一段）。
enum TeamBatchPhase {
  /// running：「开发中」。
  developing,

  /// integrating、尚未有這批的驗證工作：「整合中」。
  integrating,

  /// integrating、這批的驗證在跑或排隊（或停在部分通過）：「整合验证 1/3」。
  verifying,

  /// integrating、同一份快照的驗證全部通過、沒有進行中的：「待合入」。
  ready,

  /// integrating、這批有驗證未通過：「验证未通过」。
  failed,

  /// integrating、沒有未通過的，但有項目最新一次已中斷（後端重啟、被取消）、沒有進行中的：「验证已中断」。
  interrupted,
}

/// 一個批次的驗證進度：[snapshot] 是這批最新的一份快照（內容雜湊，舊後端是提交；沒有驗證工作時是 null）；[total] 是驗證
/// 項目數，[passed] 是這份快照已通過的項目數，[active] 是進行中（排隊或執行）的項目數，[failed] 是最新一次未通過的項目數，
/// [interrupted] 是最新一次已中斷的項目數。
typedef TeamBatchVerify = ({String? snapshot, int passed, int total, int active, int failed, int interrupted});

/// 同一份快照的比對鍵：內容雜湊（後端照它沿用結果；只改了提交訊息時提交不同、內容相同），舊後端沒有時用提交。
String teamVerifySnapshot(TeamVerifyJob job) => job.contentHash.isNotEmpty ? job.contentHash : job.commit;

/// 認統籌的會話：目前的統籌席位（原席、代理席、當值），加上曾經的統籌席位（休假結束後代理席位封存，它當時
/// 排的驗證仍算統籌的）。
bool Function(String sessionId) teamLeaderSession(TeamSummary team) => (sessionId) {
  if (team.isLeadershipSession(sessionId)) return true;
  final member = team.memberBySession(sessionId);
  if (member == null) return false;
  return member.leadershipSeat == 'primary' ||
      member.leadershipSeat == 'deputy' ||
      member.role == 'leader' ||
      member.role == 'acting_leader';
};

/// 從頁面要求的驗證記在 `requests` 的這個鍵（後端的 `PAGE_REQUESTER`）。
const teamVerifyPageRequester = 'page';

/// 統籌最近一次要求這個驗證工作的時刻；不是統籌（也不是從頁面）要求的是 null。
/// - 新後端照每位要求者的時刻（`requests`），只看統籌與頁面那幾次：成員後來要求同一份內容不會把時刻往後推。
/// - 沒有逐人時刻的（舊後端、升級前的工作）：要求者含統籌或沒有要求者時，照整體的要求時刻，再沒有就照排隊時間。
int? teamLeaderRequestAt(TeamVerifyJob job, bool Function(String sessionId) isLeader) {
  if (job.requests.isNotEmpty) {
    int? best;
    for (final MapEntry(key: who, value: at) in job.requests.entries) {
      if (who != teamVerifyPageRequester && !isLeader(who)) continue;
      if (best == null || at > best) best = at;
    }
    return best;
  }
  final asked = job.requesters.isEmpty || job.requesters.any(isLeader);
  return asked ? (job.requestedAt ?? job.queuedAt) : null;
}

/// 「這批的驗證」：先挑出這批的那一份快照，該快照的工作不分要求者都算（含沿用的結果）。
/// - 新後端（批次有 `integratingAt`）：只從本批次開始後的統籌要求（[teamLeaderRequestAt]）挑快照（[teamVerifySnapshot]）。
///   整合開始前的要求，只有當時仍在排隊或執行的工作才算；整合開始後的要求含沿用結果。依要求時刻取最新快照，
///   前一批或較舊的快照晚完成都不會蓋掉它。
/// - 舊後端（沒有 `integratingAt`）：照統籌要求的工作的排隊時間，一份快照裡統籌最早一次排入不早於批次開始才屬於這一批，
///   取統籌最晚一次排入最晚的那一份。
/// - 每個項目只看最新排進來的那一次（失敗後重跑，看重跑的那一次）。
/// - 項目數取驗證設定的項目（[TeamVerifyReport.definitions]），加上這份快照跑過、設定裡沒有的名稱；設定讀不到時只照跑過的算。
/// [isLeader] 認統籌的會話（[teamLeaderSession]）；沒給時每位要求者都算。
TeamBatchVerify teamBatchVerify(
  TeamBatch batch,
  TeamVerifyReport? report, {
  bool Function(String sessionId)? isLeader,
}) {
  const none = (snapshot: null, passed: 0, total: 0, active: 0, failed: 0, interrupted: 0);
  if (report == null) return none;
  final leader = isLeader ?? (_) => true;
  String? snapshot;
  final since = batch.integratingAt;
  if (since != null) {
    var newest = -1;
    for (final job in report.jobs) {
      final key = teamVerifySnapshot(job);
      final at = teamLeaderRequestAt(job, leader);
      if (key.isEmpty || at == null || at < batch.startedAt) continue;
      final finished = job.finishedAt;
      if (at < since && finished != null && finished < since) continue;
      if (at > newest) {
        newest = at;
        snapshot = key;
      }
    }
  } else {
    final first = <String, int>{};
    final last = <String, int>{};
    for (final job in report.jobs) {
      final key = teamVerifySnapshot(job);
      if (key.isEmpty || !(job.requesters.isEmpty || job.requesters.any(leader))) continue;
      first[key] = math.min(first[key] ?? job.queuedAt, job.queuedAt);
      last[key] = math.max(last[key] ?? job.queuedAt, job.queuedAt);
    }
    var newest = -1;
    for (final MapEntry(:key, value: at) in last.entries) {
      if (first[key]! < batch.startedAt || at <= newest) continue;
      newest = at;
      snapshot = key;
    }
  }
  if (snapshot == null) return none;
  final latest = <String, TeamVerifyJob>{};
  for (final job in report.jobs) {
    if (teamVerifySnapshot(job) != snapshot || job.name.isEmpty) continue;
    final seen = latest[job.name];
    if (seen == null || job.queuedAt > seen.queuedAt) latest[job.name] = job;
  }
  final names = {
    for (final definition in report.definitions)
      if (definition.name.isNotEmpty) definition.name,
    ...latest.keys,
  };
  return (
    snapshot: snapshot,
    passed: latest.values.where((job) => job.status == 'passed').length,
    total: names.length,
    active: latest.values.where((job) => job.active).length,
    failed: latest.values.where((job) => job.failed).length,
    interrupted: latest.values.where((job) => job.status == 'interrupted').length,
  );
}

/// 批次的階段：running 是「开发中」；integrating 照這批的驗證（見 [teamBatchVerify]）。
TeamBatchPhase teamBatchPhase(TeamBatch batch, TeamBatchVerify verify) {
  if (!batch.integrating) return TeamBatchPhase.developing;
  if (verify.snapshot == null) return TeamBatchPhase.integrating;
  if (verify.failed > 0) return TeamBatchPhase.failed;
  if (verify.active == 0 && verify.total > 0 && verify.passed >= verify.total) return TeamBatchPhase.ready;
  // 中斷的項目要重跑才會有結果：沒有進行中的就寫出來，不靜止在「整合验证 2/3」。
  if (verify.active == 0 && verify.interrupted > 0) return TeamBatchPhase.interrupted;
  return TeamBatchPhase.verifying;
}

/// 膠囊要畫的內容。[title] 是批次的名稱（沒有批次時是 null，畫的時候可以截斷）；[detail] 接在名稱後面（階段與人數）；
/// [busy] 時前面轉圈（有成員工作中或驗證在跑），不然是靜止的圖示。[label] 是讀屏念的完整狀態。
class TeamPillState {
  const TeamPillState({
    required this.title,
    required this.detail,
    required this.busy,
    this.phase,
    this.verify,
    this.working = 0,
    this.verifying = 0,
    this.moreBatches = 0,
  });

  final String? title;
  final String detail;
  final bool busy;

  /// 有批次時的階段（沒有批次時是 null）。
  final TeamBatchPhase? phase;
  final TeamBatchVerify? verify;

  /// 工作中的成員數（不算統籌，不算等你批准或回答的）。
  final int working;

  /// 進行中（執行或排隊）的驗證數（摘要的 `verifyRunning + verifyQueued`）。
  final int verifying;

  /// 另外還有幾批未結束（只顯示最近更新的那一批）。
  final int moreBatches;

  /// 整行的文字（批次名稱 · 階段 · …）。
  String get text => [?title, detail].join(' · ');

  String get label => '团队工作：$text';

  @override
  bool operator ==(Object other) =>
      other is TeamPillState &&
      other.title == title &&
      other.detail == detail &&
      other.busy == busy &&
      other.phase == phase &&
      other.verify == verify &&
      other.working == working &&
      other.verifying == verifying &&
      other.moreBatches == moreBatches;

  @override
  int get hashCode => Object.hash(title, detail, busy, phase, verify, working, verifying, moreBatches);
}

/// 工作中的成員數：照活躍人數（[teamActiveCount]）的口徑，扣掉統籌席位與等你批准、回答的（狀態列另有琥珀色「N 待处理」，
/// 膠囊不重複提）。
int teamWorkingMembers(TeamSummary team) =>
    team.activeMembers.where((member) => !member.isLeadershipSeat && member.isRunning && !member.isOnVacation).length;

/// 統籌停下時膠囊寫什麼；團隊沒有活動（沒有未結束的批次、沒有成員工作中、沒有驗證在跑）時是 null，照舊顯示
/// 「后台在跑」或不顯示。
/// - 有未結束的批次：整合中的優先、再照最近更新挑一批，寫「编号 名称 · 阶段」；running 有成員工作中時接「· 2 位成员工作中」；還有別批時接
///   「· 另有 1 批」。
/// - 沒有批次：「2 位成员工作中」「验证 1 项进行中」，兩者都有時用「·」接起來。
/// [verify] 是驗證清單（`GET /teams/{id}/verify`），只在有整合中的批次時讀；沒讀到時整合中的批次寫「整合中」。
TeamPillState? teamPillState(TeamSummary team, {TeamVerifyReport? verify}) {
  final working = teamWorkingMembers(team);
  final verifying = team.stats.verifyRunning + team.stats.verifyQueued;
  // 整合中的優先（避免進行中批次的變動遮蔽整合進度），其次照最近更新。
  final batches = team.openBatches
    ..sort((a, b) {
      if (a.integrating != b.integrating) return a.integrating ? -1 : 1;
      final at = b.updatedAt.compareTo(a.updatedAt);
      return at != 0 ? at : b.startedAt.compareTo(a.startedAt);
    });
  final people = working > 0 ? '$working 位成员工作中' : null;
  if (batches.isEmpty) {
    if (working == 0 && verifying == 0) return null;
    return TeamPillState(
      title: null,
      detail: [?people, if (verifying > 0) '验证 $verifying 项进行中'].join(' · '),
      busy: true,
      working: working,
      verifying: verifying,
    );
  }
  final batch = batches.first;
  final progress = teamBatchVerify(batch, verify, isLeader: teamLeaderSession(team));
  final phase = teamBatchPhase(batch, progress);
  final stage = switch (phase) {
    TeamBatchPhase.developing => ['开发中', ?people].join(' · '),
    TeamBatchPhase.integrating => '整合中',
    TeamBatchPhase.verifying => '整合验证 ${progress.passed}/${progress.total}',
    TeamBatchPhase.ready => '待合入',
    TeamBatchPhase.failed => '验证未通过',
    TeamBatchPhase.interrupted => '验证已中断',
  };
  final more = batches.length - 1;
  final name = [batch.id, batch.title].where((part) => part.isNotEmpty).join(' ');
  return TeamPillState(
    title: name.isEmpty ? '批次' : name,
    detail: [stage, if (more > 0) '另有 $more 批'].join(' · '),
    // 有人在做、驗證在跑時轉圈；只剩「待合入」「开发中」而沒有人在工作時靜止（不閃）。
    busy: working > 0 || verifying > 0 || progress.active > 0,
    phase: phase,
    verify: progress,
    working: working,
    verifying: verifying,
    moreBatches: more,
  );
}

/// 這個團隊需不需要讀驗證清單（有整合中的批次才讀；沒有批次時照摘要的驗證數寫，不讀清單）。
bool teamPillNeedsVerify(TeamSummary team) => team.openBatches.any((batch) => batch.integrating);
