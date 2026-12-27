// 左側欄成員列（聊天清單樣式）的內容（純邏輯）：第二行寫什麼、哪些成員用兩行、統籌排在最前。
// 只用團隊摘要與會話清單已有的資料，看不出來的不寫。
import 'dart:math' as math;

import '../api/models.dart' show Session;
import 'format.dart' show waitingReason;
import 'seen.dart' show needsYou;
import 'session_order.dart' show lastActive;
import 'team.dart';

/// 第二行是哪一種內容。
enum MemberLineKind {
  /// 在等你處理：前面有「待你处理」標記，文字是事由。
  waiting,

  /// 正在執行的命令或工具。
  activity,

  /// 最新回覆的第一句。
  reply,

  /// 目前任務。
  task,

  /// 最近一次會話的時間。
  recent,
}

/// 成員列的第二行；[at] 是這件事的時間（毫秒），沒有時是 null。
typedef MemberLine = ({MemberLineKind kind, String text, int? at});

/// 成員是否在等你處理：照摘要的狀態；會話清單先收到審批時不必等下一份摘要。
bool memberWaiting(TeamMember member, Session? session) =>
    member.isWaitingApproval || (session != null && needsYou(session));

final _fence = RegExp(r'^(?:`{3,}|~{3,})');
final _heading = RegExp(r'^#{1,6}\s');
final _rule = RegExp(r'^(?:[-*_]\s*){3,}$');
final _tableSeparator = RegExp(r'^\|?(?:\s*:?-{2,}:?\s*\|)+\s*(?::?-{2,}:?)?\s*\|?$');
// 中文的句末標點，或後面接空白再接大寫、中日韓文字（或到行尾）的句點：版本號、檔名、「e.g. 」裡的點不算。
final _sentenceEnd = RegExp(r'[。！？!?]|\.(?=\s+[A-Z\u4e00-\u9fff]|\s*$)');

/// 回覆的第一句：略過程式碼區塊、表格、分隔線，去掉 Markdown 記號；標題後面有內文時取內文。沒有可寫的文字時是空字串。
String firstReplySentence(String raw) {
  final lines = [for (final line in raw.split('\n')) line.trim()];
  var heading = '';
  String? fence;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final mark = _fence.stringMatch(line);
    if (fence != null) {
      if (mark != null && mark[0] == fence[0] && mark.length >= fence.length) fence = null;
      continue;
    }
    if (mark != null) {
      fence = mark;
      continue;
    }
    if (line.isEmpty || _rule.hasMatch(line)) continue;
    // 表格：表頭（下一行是分隔線）起到空行為止整段略過；只傳來一半的表格也以開頭的直線認出來。
    if (line.startsWith('|') || (i + 1 < lines.length && _tableSeparator.hasMatch(lines[i + 1]))) {
      while (i + 1 < lines.length && lines[i + 1].contains('|')) {
        i++;
      }
      continue;
    }
    final text = stripMarkdownInline(line);
    if (text.isEmpty) continue;
    if (_heading.hasMatch(line)) {
      if (heading.isEmpty) heading = text;
      continue;
    }
    final end = _sentenceEnd.firstMatch(text);
    return end == null ? text : text.substring(0, end.end);
  }
  return heading;
}

/// 命令或工具寫成一行：取第一個不是空的那一行，連續空白併成一個。
String _oneLine(String text) {
  for (final line in text.split('\n')) {
    final clean = line.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (clean.isNotEmpty) return clean;
  }
  return '';
}

/// 成員列的第二行，依序取：在等你處理的事由、正在執行的命令或工具、最新回覆的第一句、目前任務、最近一次會話時間；
/// 都沒有時是 null。[now] 決定最近一次會話要不要寫日期。
MemberLine? memberLine(TeamMember member, {Session? session, required int now}) {
  final last = session == null ? null : lastActive(session);
  if (memberWaiting(member, session)) {
    final reason = session == null ? null : waitingReason(session);
    return (
      kind: MemberLineKind.waiting,
      text: reason != null && reason.isNotEmpty ? _oneLine(reason) : '${math.max(1, member.pendingApprovals)} 项待批准',
      at: _time(session?.approval?.at) ?? _time(session?.cli?.since) ?? last,
    );
  }
  final activity = member.activity;
  if (activity != null) {
    final text = _oneLine(activity.text);
    if (text.isNotEmpty) return (kind: MemberLineKind.activity, text: text, at: _time(activity.at) ?? last);
  }
  // 舊後端沒有 latestReply 時才讀 progress。
  final reply = member.latestReply ?? member.progress;
  if (reply != null) {
    final text = firstReplySentence(reply.text);
    if (text.isNotEmpty) return (kind: MemberLineKind.reply, text: text, at: _time(reply.at) ?? last);
  }
  final code = member.taskCode ?? '';
  final title = member.taskTitle ?? '';
  if (code.isNotEmpty || title.isNotEmpty) {
    return (kind: MemberLineKind.task, text: [code, title].where((part) => part.isNotEmpty).join(' '), at: last);
  }
  if (last == null || last <= 0) return null;
  return (
    kind: MemberLineKind.recent,
    text: '最近会话 ${verifyTimeText(last, now: DateTime.fromMillisecondsSinceEpoch(now))}',
    at: last,
  );
}

int? _time(int? at) => at != null && at > 0 ? at : null;

/// 這一列要不要用兩行：工作中、在等你、有未讀、目前開啟的成員；其餘（空閒、休眠、未啟動、休假）維持一行。
bool memberUsesTwoLines(TeamMember member, {Session? session, required bool active, required bool unread}) =>
    active || unread || member.isRunning || memberWaiting(member, session);

/// 統籌排在最前：目前當值的統籌、其他統籌席位、一般成員，同一類維持原本的先後。
List<TeamMember> leadersFirst(Iterable<TeamMember> members) {
  int rank(TeamMember member) => member.isLeader
      ? 0
      : member.isLeadershipSeat
      ? 1
      : 2;
  return [
    for (var wanted = 0; wanted < 3; wanted++)
      for (final member in members)
        if (rank(member) == wanted) member,
  ];
}
