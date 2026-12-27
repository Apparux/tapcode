// 「团队动态」的群聊排法（純函式）：把 [teamSessionLayout] 的成員卡片與零散事件攤平成一則一則的訊息。
// 只照事件的 kind、ID 與時間，不讀自然語言，也不補沒有紀錄的事：
// - 訊息：派工、你的訊息、回報（完成、暫停、這一輪的結論）；
// - 執行紀錄：兩則訊息之間的回覆、進度、任務紀錄、已處理的審批與統籌收到的團隊通知，收成一列；
// - 系統事項：驗證、批次、休假、已解除的看守異常、取消與恢復，置中一行；
// - 最下面：每位工作中的成員一則「正在…」、還沒解除的異常，再來是等你處理的（[teamPendingItems]）。
import 'team.dart';
import 'team_pending.dart';
import 'team_session.dart';

/// 同一位成員對同一對象、相隔不超過這個時間的連續訊息合併（不重複頭像與標頭）。
const teamChatMergeWindowMs = 5 * 60 * 1000;

enum TeamChatMessageKind {
  /// 分派任務（統籌或你）。
  dispatch,

  /// 任務完成、或沒有任務時這一輪的結論。
  report,

  /// 任務暫停（受阻）。
  blocked,

  /// 你直接發給成員的訊息。
  user,
}

/// 訊息的一方：你、或一位成員（[sessionId]；已移出的成員只剩 [name]）。
typedef TeamChatParty = ({bool you, String? sessionId, String? name});

const TeamChatParty teamChatYou = (you: true, sessionId: null, name: null);

sealed class TeamChatRow {
  const TeamChatRow({required this.key, required this.at});

  /// 穩定的鍵：新事件進來、展開收合時同一列維持同一個鍵。
  final String key;
  final int at;
}

/// 跨日的分隔。
class TeamChatDayRow extends TeamChatRow {
  const TeamChatDayRow({required super.key, required super.at});
}

/// 一則訊息。
class TeamChatMessageRow extends TeamChatRow {
  const TeamChatMessageRow({
    required super.key,
    required super.at,
    required this.kind,
    required this.event,
    required this.from,
    required this.to,
    required this.merged,
    this.sameSender = false,
    this.card,
    this.files,
    this.paused,
  });

  final TeamChatMessageKind kind;
  final TeamEvent event;
  final TeamChatParty from;
  final TeamChatParty to;

  /// 接著上一則（同一位、同一對象、5 分鐘內）：不重複頭像與標頭。
  final bool merged;

  /// 接著同一位發出的上一則，但對象不同（連續派給幾位成員）：不重複頭像與名稱，標頭只寫對象。
  final bool sameSender;

  /// 這則訊息屬於哪一張卡片（任務的操作照它）；已移出的成員沒有。
  final TeamWorkCard? card;

  /// 改動檔案數的說明（[teamFilesLabel]）。
  final String? files;

  /// 任務現在仍因這一則而暫停：在這裡重試、轉派或不再處理。
  final TeamPendingItem? paused;

  String? get taskCode => card?.taskCode ?? event.taskCode;
  String? get taskTitle => card?.taskTitle ?? event.taskTitle;

  /// 這項任務已經結束（完成或取消）：派工只需要露出標題。
  bool get settled =>
      const {'done', 'cancelled'}.contains(card?.task?.status) ||
      (card?.log.any((event) => event.kind == 'task_done' || event.kind == 'task_cancelled') ?? false);
}

/// 收起時露出的文字：前 [lines] 個有內容的行，去掉 Markdown 標記；[more] 是後面還有沒有。
({String text, bool more}) teamChatPeek(String raw, int lines) {
  final kept = [for (final line in raw.split('\n')) progressPreviewLine(line)].where((line) => line.isNotEmpty);
  return (text: kept.take(lines).join('\n'), more: kept.length > lines);
}

/// 執行紀錄裡的一項。
typedef TeamChatStep = ({TeamEvent event, String? sessionId, TeamWorkCard? card});

/// 統籌收到的一則團隊通知（[key] 是統籌對話紀錄裡那一則的鍵）；[issue] 是含失敗、受阻、看守這類異常。
typedef TeamChatNotice = ({String key, int at, String label, bool issue});

/// 兩則訊息之間的執行紀錄與團隊通知，收成一列。連續派工之間的紀錄放在這一串派工之後，不把它們拆開。
class TeamChatProcessRow extends TeamChatRow {
  const TeamChatProcessRow({required super.key, required super.at, required this.steps, this.notices = const []});

  final List<TeamChatStep> steps;
  final List<TeamChatNotice> notices;

  /// 有紀錄的成員，照出現順序。
  List<String> get sessionIds => {for (final step in steps) ?step.sessionId}.toList();
}

/// 系統事項：置中一行小字。
class TeamChatSystemRow extends TeamChatRow {
  const TeamChatSystemRow({required super.key, required super.at, required this.event, this.card, this.paused});

  final TeamEvent event;
  final TeamWorkCard? card;

  /// 任務現在仍因這一則（例如重啟後的恢復紀錄）而暫停。
  final TeamPendingItem? paused;

  bool get verifyFailed => event.kind == 'verify' && event.verifyJob.failed;
}

/// 工作中的成員此刻的「正在…」。
class TeamChatWorkingRow extends TeamChatRow {
  const TeamChatWorkingRow({required super.key, required super.at, required this.member, required this.card});

  final TeamMember member;
  final TeamWorkCard card;
}

/// 還沒解除的異常，放在最下面：看守發現的、統籌無法接收通知（[item] 是待處理的那一項），或額度用完而手上還有任務的成員
/// （[item] 是 null）。
class TeamChatIssueRow extends TeamChatRow {
  const TeamChatIssueRow({required super.key, required super.at, required this.sessionId, this.item, this.card});

  final String? sessionId;
  final TeamPendingItem? item;
  final TeamWorkCard? card;

  bool get quota => item == null;
  String? get taskId => item?.taskId ?? card?.taskId;
  String? get taskCode => item?.taskCode ?? card?.taskCode;
  String? get taskTitle => item?.taskTitle ?? card?.taskTitle;
}

/// 等你處理的一項：審批、提問、啟動時的信任確認、終端裡的選單。
class TeamChatWaitingRow extends TeamChatRow {
  const TeamChatWaitingRow({required super.key, required super.at, required this.item});

  final TeamPendingItem item;
}

/// 等你處理的種類：其他的（暫停、看守）是異常，不算在等你處理裡。
bool teamChatWaits(TeamPendingItem item) => switch (item.kind) {
  TeamPendingKind.approval ||
  TeamPendingKind.sessionApproval ||
  TeamPendingKind.startupTrust ||
  TeamPendingKind.startupHooks ||
  TeamPendingKind.startupChoice ||
  TeamPendingKind.terminalWaiting => true,
  TeamPendingKind.pausedTask || TeamPendingKind.watchdog || TeamPendingKind.leaderUnavailable => false,
};

/// 沒有任務時，成員這一輪的結論當成回報；任務卡以回報事件為準，做完之前最新的一則結論也當成回報（成員已停下時）。
TeamBubbleEntry? _conclusionOf(TeamWorkCard card, TeamMember? member) {
  if (card.log.any((event) => const {'task_done', 'task_blocked'}.contains(event.kind))) return null;
  if (card.current && (member?.isWorking ?? false)) return null;
  for (final entry in card.replies.reversed) {
    if (entry.conclusion != null || entry.event.isConclusion) return entry;
  }
  return null;
}

/// 完成的回報自己沒有改動檔案數：用同一張卡片最後一則結論的。
String? _filesOf(TeamWorkCard card) {
  for (final entry in card.replies.reversed) {
    final label = teamFilesLabel(entry.conclusion ?? entry.event);
    if (label != null) return label;
  }
  return null;
}

/// 同一位在 5 分鐘內接著派的下一件：中間的執行紀錄留到這一串派工之後。
bool _continuesDispatch(TeamChatRow? last, TeamChatRow next) =>
    last is TeamChatMessageRow &&
    next is TeamChatMessageRow &&
    last.kind == TeamChatMessageKind.dispatch &&
    next.kind == TeamChatMessageKind.dispatch &&
    last.from == next.from &&
    next.at - last.at <= teamChatMergeWindowMs;

/// 照前面那一列決定要不要重複頭像與標頭。篩選拿掉前面的列之後也要重算，不然留下的那一則會看不出是誰說的。
TeamChatRow _joined(TeamChatRow? last, TeamChatRow next) {
  if (next is! TeamChatMessageRow) return next;
  final joins =
      last is TeamChatMessageRow &&
      next.kind != TeamChatMessageKind.user &&
      last.kind != TeamChatMessageKind.user &&
      next.from == last.from &&
      next.at - last.at <= teamChatMergeWindowMs;
  final merged = joins && next.to == last.to;
  if (next.merged == merged && next.sameSender == (joins && !merged)) return next;
  return TeamChatMessageRow(
    key: next.key,
    at: next.at,
    kind: next.kind,
    event: next.event,
    from: next.from,
    to: next.to,
    merged: merged,
    sameSender: joins && !merged,
    card: next.card,
    files: next.files,
    paused: next.paused,
  );
}

typedef _Draft = ({int at, int seq, TeamChatRow? row, TeamChatStep? step, TeamChatNotice? notice});

/// 成員正在執行的那一項。任務停止後重試、還在排隊時，執行內核給的目前任務是他上一項已結束的：手上另有未完成的任務時改用那
/// 一項，不把早已完成的寫成正在執行。
TeamWorkCard _workingCard(TeamSessionLayout layout, TeamWorkCard card) {
  if (!const {'done', 'cancelled'}.contains(card.task?.status)) return card;
  const open = {'running', 'pending', 'waiting_approval'};
  return layout.cards
          .where((other) => other.sessionId == card.sessionId && open.contains(other.task?.status))
          .lastOrNull ??
      card;
}

/// 群聊的每一列，由舊到新。[pending] 是待處理的彙總（等你處理、暫停、看守異常），[notices] 是統籌收到的團隊通知。
/// [localDay] 給測試固定時區；[now] 是今天（第一則不是今天時也放日期）。
List<TeamChatRow> teamChatRows(
  TeamSessionLayout layout,
  TeamSummary summary, {
  required int now,
  List<TeamPendingItem> pending = const [],
  List<TeamChatNotice> notices = const [],
  DateTime Function(int ms)? localDay,
}) {
  // [pending] 已去掉說同一件事的（見 [teamOpenIssues]）：留下的每一項都要看得到。
  final issues = [
    for (final item in pending)
      if (item.kind == TeamPendingKind.watchdog ||
          item.kind == TeamPendingKind.leaderUnavailable ||
          (item.kind == TeamPendingKind.pausedTask && item.event == null))
        item,
  ];
  final paused = {
    for (final item in pending)
      if (item.kind == TeamPendingKind.pausedTask) ?item.event?.seq: item,
  };
  // 還沒解除的異常畫在最下面，時間線上不重複寫同一件。
  final openIncidents = {for (final item in issues) ?item.attention?.id};
  final placed = <int>{};
  TeamPendingItem? pausedBy(TeamEvent event) {
    final item = paused[event.seq];
    if (item != null) placed.add(event.seq);
    return item;
  }

  final leaderId = summary.connectedLeaderMember?.sessionId;
  final drafts = <_Draft>[];
  final tail = <TeamChatRow>[];
  TeamChatParty party(String? sessionId, [String? name]) => (you: false, sessionId: sessionId, name: name);

  void step(TeamEvent event, TeamWorkCard? card) => drafts.add((
    at: event.createdAt,
    seq: event.seq,
    row: null,
    step: (event: event, sessionId: event.sessionId ?? card?.sessionId, card: card),
    notice: null,
  ));
  void row(TeamChatRow value, int seq) => drafts.add((at: value.at, seq: seq, row: value, step: null, notice: null));
  void system(TeamEvent event, [TeamWorkCard? card]) {
    if (event.isWatchdog && !event.watchdogResolved && openIncidents.contains(event.incidentId)) return;
    // 等待批准、等待回答不是異常，審批那一則已寫清楚：收進執行紀錄。
    if (event.isWatchdog && (event.watchdogAttention?.isWaiting ?? false)) return step(event, card);
    row(
      TeamChatSystemRow(
        key: 'sys:${event.seq}',
        at: event.createdAt,
        event: event,
        card: card,
        paused: pausedBy(event),
      ),
      event.seq,
    );
  }

  // 一次分派給好幾位時，同一筆事件開出好幾張卡片：第二則起的鍵帶上任務。
  final messageKeys = <String>{};
  void message(
    TeamChatMessageKind kind,
    TeamEvent event,
    TeamChatParty from,
    TeamChatParty to, {
    TeamWorkCard? card,
    String? files,
  }) => row(
    TeamChatMessageRow(
      key: messageKeys.add('msg:${event.seq}') ? 'msg:${event.seq}' : 'msg:${event.seq}:${card?.key}',
      at: event.createdAt,
      kind: kind,
      event: event,
      from: from,
      to: to,
      merged: false,
      card: card,
      files: files,
      paused: pausedBy(event),
    ),
    event.seq,
  );

  for (final card in layout.cards) {
    final member = summary.memberBySession(card.sessionId);
    final owner = party(card.sessionId);
    final anchor = card.anchor;
    // 你直接派的、直接說的，回報的對象是你；其餘是統籌。
    final byYou =
        card.kind == TeamWorkKind.direct || (card.kind == TeamWorkKind.task && anchor?.kind == 'member_update');
    final sender = byYou ? teamChatYou : party(leaderId);
    if (anchor != null) {
      if (card.kind == TeamWorkKind.direct) {
        message(TeamChatMessageKind.user, anchor, teamChatYou, owner, card: card);
      } else if (anchor.kind == 'dispatch' || (byYou && !anchor.isConclusion)) {
        final from = byYou ? teamChatYou : party(anchor.sessionId ?? leaderId);
        message(TeamChatMessageKind.dispatch, anchor, from, owner, card: card);
      }
    }
    final conclusion = _conclusionOf(card, member);
    for (final entry in card.replies) {
      if (identical(entry, conclusion) || entry == conclusion) {
        message(
          TeamChatMessageKind.report,
          entry.event,
          owner,
          sender,
          card: card,
          files: teamFilesLabel(entry.conclusion ?? entry.event),
        );
      } else {
        step(entry.event, card);
      }
    }
    for (final event in card.log) {
      switch (event.kind) {
        case 'task_done':
          message(
            TeamChatMessageKind.report,
            event,
            party(event.sessionId ?? card.sessionId),
            sender,
            card: card,
            files: teamFilesLabel(event) ?? _filesOf(card),
          );
        case 'task_blocked':
          message(TeamChatMessageKind.blocked, event, party(event.sessionId ?? card.sessionId), sender, card: card);
        case 'task_cancelled' || 'recovery' || 'team_watchdog':
          system(event, card);
        default:
          step(event, card);
      }
    }
    for (final event in card.approvals) {
      if (event.approvalResolved) step(event, card);
    }
    if (card.current && member != null && member.isRunning && !card.waitingApproval) {
      final working = _workingCard(layout, card);
      final since = working.task?.deliveredAt ?? working.at;
      tail.add(TeamChatWorkingRow(key: 'work:${member.sessionId}', at: since, member: member, card: working));
    }
    final status = card.task?.status;
    if (card.current &&
        card.kind == TeamWorkKind.task &&
        member != null &&
        member.isQuotaExhausted &&
        !const {'done', 'cancelled', 'blocked'}.contains(status)) {
      tail.add(
        TeamChatIssueRow(key: 'issue:quota:${card.taskId}', at: card.lastAt, sessionId: card.sessionId, card: card),
      );
    }
  }
  for (final event in layout.loose) {
    switch (event.kind) {
      case 'user_msg':
        message(
          TeamChatMessageKind.user,
          event,
          teamChatYou,
          party(event.payload['targetSessionId'] as String?, event.targetName),
        );
      case 'approval' when !event.approvalResolved:
        break;
      case 'reply' || 'member_update' || 'approval' || 'task_progress':
        step(event, null);
      case 'dispatch':
        message(TeamChatMessageKind.dispatch, event, party(event.sessionId ?? leaderId), party(null, event.targetName));
      case 'task_done' || 'task_blocked':
        message(
          event.kind == 'task_done' ? TeamChatMessageKind.report : TeamChatMessageKind.blocked,
          event,
          party(event.sessionId),
          party(leaderId),
          files: teamFilesLabel(event),
        );
      default:
        system(event);
    }
  }
  // 暫停的那一則沒有自己的一列時放在最下面：數到的每一項都要看得到。
  final unplaced = [
    for (final MapEntry(key: seq, value: item) in paused.entries)
      if (!placed.contains(seq)) item,
  ];
  for (final item in [...issues, ...unplaced]) {
    final card = item.taskId == null ? null : layout.cards.where((card) => card.taskId == item.taskId).lastOrNull;
    tail.add(
      TeamChatIssueRow(key: 'issue:${item.id}', at: item.sinceMs, sessionId: item.sessionId, item: item, card: card),
    );
  }
  // 統籌自己在等你的那一項由會話頁畫在這份清單下面，不重複放一列。
  for (final item in pending) {
    if (teamChatWaits(item) && !item.isScreenLeader) {
      tail.add(TeamChatWaitingRow(key: 'wait:${item.id}', at: item.sinceMs, item: item));
    }
  }
  for (final notice in notices) {
    drafts.add((at: notice.at, seq: 0, row: null, step: null, notice: notice));
  }
  drafts.sort((a, b) => a.at != b.at ? a.at.compareTo(b.at) : a.seq.compareTo(b.seq));
  // 工作中的在前、異常接著、等你的在最後面；各自照開始的時間排，同時開始的照鍵排，重算時順序不變。
  int rankOf(TeamChatRow row) => switch (row) {
    TeamChatWaitingRow() => 2,
    TeamChatIssueRow() => 1,
    _ => 0,
  };
  tail.sort((a, b) {
    final rank = rankOf(a) - rankOf(b);
    if (rank != 0) return rank;
    return a.at != b.at ? a.at.compareTo(b.at) : a.key.compareTo(b.key);
  });

  DateTime day(int ms) {
    final date = localDay?.call(ms) ?? DateTime.fromMillisecondsSinceEpoch(ms);
    return DateTime(date.year, date.month, date.day);
  }

  final rows = <TeamChatRow>[];
  var steps = <TeamChatStep>[];
  var held = <TeamChatNotice>[];
  var stepsKey = '';
  var stepsAt = 0;
  var lastDay = day(now);
  if (drafts.isNotEmpty && day(drafts.first.at) != lastDay) lastDay = DateTime(0);
  void flush() {
    if (steps.isEmpty && held.isEmpty) return;
    rows.add(TeamChatProcessRow(key: stepsKey, at: stepsAt, steps: steps, notices: held));
    steps = [];
    held = [];
  }

  for (final draft in drafts) {
    final today = day(draft.at);
    if (today != lastDay) {
      flush();
      rows.add(TeamChatDayRow(key: 'day:${today.year}-${today.month}-${today.day}', at: draft.at));
      lastDay = today;
    }
    if (draft.row == null) {
      // 鍵跟著第一項紀錄前面的那一列：後面再多幾項紀錄、或再派一件時，展開狀態不掉。
      if (steps.isEmpty && held.isEmpty) {
        stepsKey = 'steps:${rows.lastOrNull?.key ?? draft.notice?.key ?? 'seq:${draft.seq}'}';
        stepsAt = draft.at;
      }
      if (draft.step case final value?) steps.add(value);
      if (draft.notice case final value?) held.add(value);
      continue;
    }
    final next = draft.row!;
    if (!_continuesDispatch(rows.lastOrNull, next)) flush();
    rows.add(_joined(rows.lastOrNull, next));
  }
  flush();
  return [...rows, ...tail];
}

/// 只看一位成員：他發出、收到的訊息，他的執行紀錄、任務的系統事項與「正在…」；日期分隔只留底下還有內容的。
List<TeamChatRow> filterTeamChatRows(List<TeamChatRow> rows, String? sessionId) {
  if (sessionId == null) return rows;
  return _keep(
    rows,
    (row) => switch (row) {
      TeamChatDayRow() => row,
      TeamChatMessageRow() => row.from.sessionId == sessionId || row.to.sessionId == sessionId ? row : null,
      TeamChatProcessRow() => switch ([
        for (final step in row.steps)
          if (step.sessionId == sessionId) step,
      ]) {
        [] => null,
        final steps => TeamChatProcessRow(key: row.key, at: row.at, steps: steps),
      },
      TeamChatSystemRow() => (row.card?.sessionId ?? row.event.sessionId) == sessionId ? row : null,
      TeamChatWorkingRow() => row.member.sessionId == sessionId ? row : null,
      TeamChatIssueRow() => row.sessionId == sessionId ? row : null,
      TeamChatWaitingRow() => row.item.sessionId == sessionId ? row : null,
    },
  );
}

/// 留下 [pick] 給的列：日期分隔只留底下還有內容的，頭像與標頭照留下來的前一列重算。
List<TeamChatRow> _keep(List<TeamChatRow> rows, TeamChatRow? Function(TeamChatRow row) pick) {
  final kept = <TeamChatRow>[];
  for (final row in rows) {
    final next = pick(row);
    if (next == null) continue;
    if (next is TeamChatDayRow && kept.lastOrNull is TeamChatDayRow) kept.removeLast();
    kept.add(_joined(kept.lastOrNull, next));
  }
  if (kept.lastOrNull is TeamChatDayRow) kept.removeLast();
  return kept;
}

/// 只看其中一種：概況列的三項；「筛选」裡的失敗的驗證與額度用完（[noted]）、統籌收到的團隊通知（全部、或只看含異常的）。
enum TeamChatFocus { waiting, failed, working, noted, notices, issueNotices }

/// 打開頁面先要知道的三件事，各是哪幾列（照出現的順序）。
typedef TeamChatGlance = ({
  List<TeamChatWaitingRow> waiting,
  List<TeamChatRow> failed,
  List<TeamChatWorkingRow> working,
  List<TeamChatRow> noted,
});

/// 等你處理的、異常、正在執行的。前兩項就是「待处理」（[teamPendingItems]），加起來等於狀態列的數字：異常是任務暫停或
/// 受阻、看守異常、統籌無法接收通知。驗證失敗（同一個項目後來通過的不算）與額度用完不必你採取行動，只留在 [noted]，
/// 不計入任何數字。
TeamChatGlance teamChatGlance(List<TeamChatRow> rows) {
  final verify = <String, TeamChatSystemRow>{};
  for (final row in rows) {
    if (row is TeamChatSystemRow && row.event.kind == 'verify' && !row.event.verifyJob.active) {
      verify[row.event.verifyJob.name] = row;
    }
  }
  final failedVerify = {
    for (final row in verify.values)
      if (row.verifyFailed || row.event.verifyJob.status == 'interrupted') row,
  };
  return (
    waiting: rows.whereType<TeamChatWaitingRow>().toList(),
    failed: [
      for (final row in rows)
        if ((row is TeamChatIssueRow && !row.quota) ||
            (row is TeamChatMessageRow && row.paused != null) ||
            (row is TeamChatSystemRow && row.paused != null))
          row,
    ],
    working: rows.whereType<TeamChatWorkingRow>().toList(),
    noted: [
      for (final row in rows)
        if ((row is TeamChatIssueRow && row.quota) || failedVerify.contains(row)) row,
    ],
  );
}

/// 只看其中一種：留下的正好是那一項數到的列，不夾帶別的；團隊通知平時收在執行紀錄裡，只看通知時一則一列。
List<TeamChatRow> focusTeamChatRows(List<TeamChatRow> rows, TeamChatGlance glance, TeamChatFocus? focus) {
  if (focus == null) return rows;
  if (focus == TeamChatFocus.notices || focus == TeamChatFocus.issueNotices) {
    return _keep([
      for (final row in rows)
        if (row is TeamChatDayRow)
          row
        else if (row is TeamChatProcessRow)
          for (final notice in row.notices)
            if (notice.issue || focus == TeamChatFocus.notices)
              TeamChatProcessRow(key: 'notice:${notice.key}', at: notice.at, steps: const [], notices: [notice]),
    ], (row) => row);
  }
  final keys = {
    for (final row in switch (focus) {
      TeamChatFocus.waiting => glance.waiting,
      TeamChatFocus.working => glance.working,
      TeamChatFocus.noted => glance.noted,
      _ => glance.failed,
    })
      row.key,
  };
  return _keep(rows, (row) => row is TeamChatDayRow || keys.contains(row.key) ? row : null);
}

/// 從流程、面板、狀態列、通知跳來時要看的那一列。[target] 是卡片（`task:`、`msg:`、`work:`）、事件（`event:<seq>`）、驗證
/// （`verify:<jobId>`）、待處理（`wait:<id>`）或團隊通知的鍵；找不到時是 null。[part] 是那一列裡的哪一項（收在執行紀錄裡的）。
///
/// 一項任務有好幾則訊息：先看現在要你處理的，再看異常、暫停、正在進行，都沒有時看最後的回報，再來是派工。
({TeamChatRow row, String? part})? teamChatTarget(List<TeamChatRow> rows, String target) {
  for (final row in rows) {
    if (row.key == target) return (row: row, part: null);
  }
  final seq = target.startsWith('event:') ? int.tryParse(target.substring('event:'.length)) : null;
  if (seq != null) {
    for (final row in rows) {
      if (switch (row) {
        TeamChatMessageRow() => row.event.seq == seq,
        TeamChatSystemRow() => row.event.seq == seq,
        TeamChatWaitingRow() => row.item.event?.seq == seq,
        TeamChatIssueRow() => row.item?.event?.seq == seq,
        _ => false,
      }) {
        return (row: row, part: null);
      }
    }
  }
  if (target.startsWith('verify:')) {
    final job = target.substring('verify:'.length);
    final found = rows
        .where((row) => row is TeamChatSystemRow && row.event.kind == 'verify' && row.event.verifyJob.jobId == job)
        .lastOrNull;
    return found == null ? null : (row: found, part: null);
  }
  for (final row in rows.whereType<TeamChatProcessRow>()) {
    if (seq != null && row.steps.any((step) => step.event.seq == seq)) return (row: row, part: 'step:$seq');
    if (row.notices.any((notice) => notice.key == target)) return (row: row, part: 'notice:$target');
  }
  final taskId = target.startsWith('task:') ? target.substring('task:'.length) : null;
  int? rank(TeamChatRow row) => switch (row) {
    TeamChatWaitingRow() when taskId != null && row.item.taskId == taskId => 5,
    TeamChatIssueRow() when row.card?.key == target || (taskId != null && row.taskId == taskId) => 4,
    TeamChatMessageRow() when row.card?.key == target => switch (row.kind) {
      _ when row.paused != null => 4,
      TeamChatMessageKind.dispatch || TeamChatMessageKind.user => 1,
      _ => 2,
    },
    TeamChatSystemRow() when row.card?.key == target => row.paused != null ? 4 : 0,
    TeamChatWorkingRow() when row.card.key == target => 3,
    TeamChatProcessRow() when row.steps.any((step) => step.card?.key == target) => 0,
    _ => null,
  };
  TeamChatRow? found;
  var best = -1;
  for (final row in rows) {
    final value = rank(row);
    if (value != null && value >= best) (found, best) = (row, value);
  }
  return found == null ? null : (row: found, part: null);
}

/// 已經看過的：訊息照時間，最下面那幾項（異常、等你處理）照鍵——它們的時間是開始等的時刻，可能比看過的還早。
typedef TeamChatSeen = ({int at, Set<String> keys});

/// 「团队动态」的未讀數：成員的訊息、異常與等你處理的各算一件，執行紀錄、驗證結果、額度用完與一般的系統事項不算；[urgent] 是裡面有
/// 要你處理的或失敗的。第一次載入時已經有的、正在看這一頁時（[reading]）都算看過。
({int count, bool urgent, TeamChatSeen seen}) teamChatUnread(
  List<TeamChatRow> rows, {
  required TeamChatSeen? seen,
  required bool reading,
}) {
  var latest = seen?.at ?? 0;
  final tail = <String>{};
  var count = 0;
  var urgent = false;
  for (final row in rows) {
    final (bool counts, bool alarming) = switch (row) {
      TeamChatIssueRow() => (!row.quota, true),
      TeamChatWaitingRow() => (true, true),
      TeamChatMessageRow() => (row.kind != TeamChatMessageKind.user, row.kind == TeamChatMessageKind.blocked),
      TeamChatSystemRow() => (row.paused != null, true),
      TeamChatProcessRow() => (row.notices.any((notice) => notice.issue && notice.at > (seen?.at ?? 0)), true),
      _ => (false, false),
    };
    if (row is TeamChatIssueRow || row is TeamChatWaitingRow) tail.add(row.key);
    if (row is! TeamChatWorkingRow) {
      if (row.at > latest) latest = row.at;
      if (row is TeamChatProcessRow) {
        for (final notice in row.notices) {
          if (notice.at > latest) latest = notice.at;
        }
      }
    }
    if (!counts || seen == null || reading) continue;
    final fresh = switch (row) {
      TeamChatIssueRow() || TeamChatWaitingRow() => !seen.keys.contains(row.key),
      TeamChatProcessRow() => true,
      _ => row.at > seen.at,
    };
    if (!fresh) continue;
    count++;
    urgent = urgent || alarming;
  }
  return (count: count, urgent: urgent, seen: seen == null || reading ? (at: latest, keys: tail) : seen);
}

/// 已進行的時間，只寫到分鐘：每秒都在變的數字會一直引人去看。
String teamChatElapsed(int ms) {
  final minutes = ms ~/ 60000;
  if (minutes < 1) return '不到 1 分';
  if (minutes < 60) return '$minutes 分';
  return minutes % 60 == 0 ? '${minutes ~/ 60} 小时' : '${minutes ~/ 60} 小时 ${minutes % 60} 分';
}
