// 會話底下狀態列的「整体状况」：整台機器上幾個會話在工作、幾個在等你，方案額度，今天花了多少。數字都是現成的：
// 會話清單、伺服器推來的額度（事件連線的 quota）、用量統計。對應 web/src/statusOverview.ts，逐行搬過來；測試在
// test/logic/status_overview_test.dart（搬自 web/src/statusOverview.test.ts）。
// 沒搬 quotaLines（滑過時每個 CLI 一行的寫法）：網頁端除了測試沒有地方用它。
import 'dart:math' as math;

import '../api/models.dart';
import 'limits.dart';
import 'seen.dart';
import 'session_list.dart' show visibleSessions;
import 'team.dart' show TeamSummary;
import 'team_session.dart' show FallbackTeamGroup, TeamSessionInfo, excludeTeamSessions;

/// JS 的 Math.round：剛好一半時往正無限大進位。
int _round(num value) {
  final down = value.floor();
  return value - down >= 0.5 ? down + 1 : down;
}

/// 統一計數口徑的可見一般會話：先過濾 [visibleSessions] 並排除團隊成員會話，
/// 讓側欄、頂欄角標與 [workCounts] 一致。
List<Session> countableSessions(List<Session> sessions, {String? activeId, Map<String, TeamSessionInfo>? teamIndex}) {
  final visible = visibleSessions(sessions, activeId);
  final list = teamIndex != null ? excludeTeamSessions(visible, teamIndex) : visible;
  return [
    for (final session in list)
      if ((session.teamId ?? '').isEmpty) session,
  ];
}

/// 統一口徑的待處理（等你回應）會話清單：已排除隱藏、被接替與團隊成員會話。
List<Session> waitingSessions(
  List<Session> sessions, {
  String? activeId,
  Map<String, TeamSessionInfo>? teamIndex,
  bool excludeActive = false,
}) => [
  for (final session in countableSessions(sessions, activeId: activeId, teamIndex: teamIndex))
    if (needsYou(session) && (!excludeActive || session.id != activeId)) session,
];

bool _preferFlowFor(TeamSummary team, bool Function(TeamSummary team)? preferFlowPending) => preferFlowPending != null
    ? preferFlowPending(team)
    : (team.attentionCount ?? team.stats.attentionCount) != null || team.flowPendingCount != null;

/// 有待批准／受阻告警的團隊清單（與側欄團隊卡片的告警口徑一致）。
List<TeamSummary> waitingTeams(
  List<TeamSummary> teams, {
  bool Function(TeamSummary team)? watchdogEnabled,
  bool Function(TeamSummary team)? preferFlowPending,
  String? excludeTeamId,
}) => [
  for (final team in teams)
    if (team.id != excludeTeamId &&
        team.alertCountFor(
              watchdogEnabled: watchdogEnabled?.call(team) ?? false,
              preferFlowPending: _preferFlowFor(team, preferFlowPending),
            ) >
            0)
      team,
];

/// `/teams` 尚未抵達時的降級團隊待處理清單。
List<FallbackTeamGroup> waitingFallbackTeams(List<FallbackTeamGroup> groups, {String? excludeTeamId}) => [
  for (final group in groups)
    if (group.teamId != excludeTeamId && group.waitingCount > 0) group,
];

/// 團隊待批准／受阻的合計數，用於匯入全域待處理角標與側欄篩選。
int teamWaitingCount(
  List<TeamSummary> teams,
  List<FallbackTeamGroup> fallbackTeams, {
  bool Function(TeamSummary team)? watchdogEnabled,
  bool Function(TeamSummary team)? preferFlowPending,
  String? excludeTeamId,
}) {
  var total = 0;
  for (final team in teams) {
    if (team.id == excludeTeamId) continue;
    total += team.alertCountFor(
      watchdogEnabled: watchdogEnabled?.call(team) ?? false,
      preferFlowPending: _preferFlowFor(team, preferFlowPending),
    );
  }
  for (final group in fallbackTeams) {
    if (group.teamId == excludeTeamId) continue;
    total += group.waitingCount;
  }
  return total;
}

/// 全域待處理巡檢的目標（一般會話、團隊、或降級團隊主會話），供 Alt+Shift+↑/↓ 與手機快捷跳轉共用。
sealed class AttentionTarget {
  const AttentionTarget();
}

class SessionAttentionTarget extends AttentionTarget {
  const SessionAttentionTarget(this.sessionId);

  final String sessionId;
}

class TeamAttentionTarget extends AttentionTarget {
  const TeamAttentionTarget(this.team);

  final TeamSummary team;
}

class FallbackTeamAttentionTarget extends AttentionTarget {
  const FallbackTeamAttentionTarget(this.group);

  final FallbackTeamGroup group;
}

/// 在一般「等你／未讀」會話與有待批告警的團隊之間順時針或逆時針巡檢下一個目標。
AttentionTarget? nextAttentionTarget({
  required List<Session> orderedSessions,
  required List<TeamSummary> teams,
  required List<FallbackTeamGroup> fallbackTeams,
  required int delta,
  bool Function(TeamSummary team)? watchdogEnabled,
  bool Function(TeamSummary team)? preferFlowPending,
  String? currentSessionId,
  String? currentTeamId,
}) {
  final targets = <AttentionTarget>[];
  for (final team in teams) {
    if (team.alertCountFor(
              watchdogEnabled: watchdogEnabled?.call(team) ?? false,
              preferFlowPending: _preferFlowFor(team, preferFlowPending),
            ) >
            0 ||
        team.id == currentTeamId) {
      targets.add(TeamAttentionTarget(team));
    }
  }
  for (final group in fallbackTeams) {
    if (group.waitingCount > 0 || group.teamId == currentTeamId) {
      targets.add(FallbackTeamAttentionTarget(group));
    }
  }
  for (final session in orderedSessions) {
    if (needsYou(session) || isUnread(session) || session.id == currentSessionId) {
      targets.add(SessionAttentionTarget(session.id));
    }
  }
  if (targets.isEmpty) return null;
  bool isCurrent(AttentionTarget t) => switch (t) {
    SessionAttentionTarget(:final sessionId) => currentTeamId == null && sessionId == currentSessionId,
    TeamAttentionTarget(:final team) => currentTeamId != null && team.id == currentTeamId,
    FallbackTeamAttentionTarget(:final group) => currentTeamId != null && group.teamId == currentTeamId,
  };
  bool isActionable(AttentionTarget t) => switch (t) {
    SessionAttentionTarget(:final sessionId) => () {
      final s = orderedSessions.where((item) => item.id == sessionId).firstOrNull;
      return s != null && (needsYou(s) || isUnread(s));
    }(),
    TeamAttentionTarget(:final team) =>
      team.alertCountFor(
            watchdogEnabled: watchdogEnabled?.call(team) ?? false,
            preferFlowPending: _preferFlowFor(team, preferFlowPending),
          ) >
          0,
    FallbackTeamAttentionTarget(:final group) => group.waitingCount > 0,
  };
  final start = targets.indexWhere(isCurrent);
  final count = targets.length;
  for (var step = 1; step <= count; step++) {
    final index = start == -1
        ? (delta > 0 ? step - 1 : count - step)
        : (((start + delta * step) % count) + count) % count;
    final candidate = targets[index];
    if (!isCurrent(candidate) && isActionable(candidate)) return candidate;
  }
  return null;
}

/// 正在工作（CLI 忙著，或這一輪停下來等子代理）的有幾個；在等你的是哪幾個（先列先開的）。
({int working, List<Session> waiting}) workCounts(
  List<Session> sessions, {
  String? activeId,
  Map<String, TeamSessionInfo>? teamIndex,
}) {
  final live = [
    for (final session in countableSessions(sessions, activeId: activeId, teamIndex: teamIndex))
      if (session.status == 'running') session,
  ];
  final waiting = live.where(needsYou).toList();
  return (
    working: live
        .where(
          (session) =>
              !waiting.any((item) => identical(item, session)) &&
              (session.cli?.state == 'busy' || session.cli?.state == 'background'),
        )
        .length,
    waiting: waiting,
  );
}

/// 用得最多的時間窗（快用完時最該看的那一個）；沒有數字時沒有。
Pace? tightest(List<Pace> windows) {
  Pace? most;
  for (final window in windows) {
    if (most == null || window.usedPercent > most.usedPercent) most = window;
  }
  return most;
}

/// 用了幾成：整數，最多 100。
int percent(Limit window) => math.min(100, _round(window.usedPercent));

final _endsWithWord = RegExp(r'[A-Za-z0-9]$');

/// 一個時間窗怎麼寫：「5 小时额度 42%」「本周 Opus 额度 30%」；花費上限本來就是額度，寫「花费上限 50%」。
String quotaText(Limit window) {
  final label = limitLabel(window);
  if (window.kind == 'spend_limit') return '$label ${percent(window)}%';
  return '$label${_endsWithWord.hasMatch(label) ? ' ' : ''}额度 ${percent(window)}%';
}

/// 沒有自己的額度時（終端、加進來的 CLI）狀態鈕上的額度兩圈：外圈是短的時間窗（5 小時、短期，一天以內），
/// 內圈是長的（本週、某個模型的本週、本月、花費上限）；各取所有 CLI 裡用得最多的那一個，沒有數字的那一圈不畫。
({Pace? short, Pace? long}) quotaRing(List<Pace> windows) {
  bool isShort(Pace window) => window.windowMinutes != null
      ? window.windowMinutes! <= 1440
      : window.kind == 'five_hour' || window.kind == 'primary';
  return (
    short: tightest(windows.where(isShort).toList()),
    long: tightest(windows.where((window) => !isShort(window)).toList()),
  );
}

/// 額度圈旁邊的數字，疊成上下兩行小字：上面是短的（5 小時，內圈），下面是長的（本週，
/// 外圈）；這個會話用的模型自己的每週額度（Fable、Opus…）用得比整個方案的本週多時，下面寫它（`model`，跟外圈
/// 逆時針那一段同色）。只有一個時間窗時只有一行。
List<({Limit limit, bool model})> stackedQuota(RingParts parts) {
  final short = parts.short;
  final week = parts.week;
  final model = parts.model;
  final long = model != null && (week == null || model.usedPercent > week.usedPercent)
      ? (limit: model, model: true)
      : week != null
      ? (limit: week, model: false)
      : null;
  return [if (short != null) (limit: short, model: false), ?long];
}

/// 狀態鈕滑過時（也是它的無障礙名稱）寫的那一句，要緊的先寫：「1 个等你 · 2 个在工作 · 5 小时额度 37%
/// （2 小时 10 分后重置） · 本周额度 12% · 今天 $0.17」。`arcs` 是鈕上畫的那幾圈，`reset` 寫在第一圈後面。
/// 本機的 CPU 與記憶體在旁邊另一顆「本机」，不寫在這裡。
String statusSummary({
  required int working,
  required int waiting,
  required List<Limit> arcs,
  String? reset,
  String? cost,
}) => [
  if (waiting > 0) '$waiting 个等你',
  if (working > 0) '$working 个在工作',
  for (final (index, arc) in arcs.indexed)
    '${quotaText(arc)}${index == 0 && reset != null && reset.isNotEmpty ? '（$reset）' : ''}',
  if (cost != null && cost.isNotEmpty) '今天 $cost',
].join(' · ');
