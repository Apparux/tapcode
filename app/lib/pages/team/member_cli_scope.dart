// 團隊頁面上成員的狀態文字照成員會話這一刻的 CLI 狀態寫：CLI 正在重新連線模型服務時寫「正在重新连接（第 2/5 次）」，跟會話欄、
// 成員表同一句（logic/format.dart 的 retryText）。會話清單由團隊的共用範圍往下傳（[TeamMemberCliScope]，見 TeamLead.scope；
// 推入的頁面自己包），各處不必自己查；會話清單換了就重畫，團隊摘要沒變時也跟著更新。浮層（FloatPortal 是 OverlayPortal）照樣
// 拿得到。
import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../logic/format.dart' show retryText;
import '../../logic/team.dart' show TeamMember, memberStateLabel;
import '../../theme/theme.dart';
import 'team_bubble.dart' show memberStateColor;

class TeamMemberCliScope extends InheritedWidget {
  const TeamMemberCliScope({super.key, required this.sessions, required super.child});

  /// 這台的會話清單（`ServerSpace.sessions`，每次更新換一份新的清單）。
  final List<Session> sessions;

  /// 成員會話這一刻的 CLI 狀態；不在範圍內或找不到會話時是 null。
  static CliState? of(BuildContext context, String sessionId) {
    final scope = context.dependOnInheritedWidgetOfExactType<TeamMemberCliScope>();
    return scope?.sessions.where((session) => session.id == sessionId).firstOrNull?.cli;
  }

  @override
  bool updateShouldNotify(TeamMemberCliScope oldWidget) {
    final prev = oldWidget.sessions;
    final next = sessions;
    if (identical(prev, next)) return false;
    if (prev.length != next.length) return true;
    for (var i = 0; i < next.length; i++) {
      final a = prev[i];
      final b = next[i];
      if (identical(a, b)) continue;
      if (a.id != b.id || a.status != b.status || !_sameCli(a.cli, b.cli)) return true;
    }
    return false;
  }

  static bool _sameCli(CliState? a, CliState? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.state == b.state &&
        a.since == b.since &&
        a.workingSince == b.workingSince &&
        a.workedMs == b.workedMs &&
        a.agents == b.agents &&
        a.workflows == b.workflows &&
        a.shells == b.shells &&
        a.prompt == b.prompt &&
        a.waitGraceSince == b.waitGraceSince &&
        a.screenApprovals == b.screenApprovals &&
        a.reconnecting?.attempt == b.reconnecting?.attempt &&
        a.reconnecting?.max == b.reconnecting?.max &&
        a.step?.tool == b.step?.tool &&
        a.step?.text == b.step?.text &&
        a.step?.open == b.step?.open;
  }
}

/// 成員狀態文字（[memberStateLabel]），照成員會話這一刻的 CLI 狀態。
String memberStateText(BuildContext context, TeamMember member) =>
    memberStateLabel(member, cli: TeamMemberCliScope.of(context, member.sessionId));

/// 成員狀態的顏色（[memberStateColor]）：工作中而正在重新連線時是次級字色，不用成功綠。
Color memberStateTint(BuildContext context, TapColors c, TeamMember member) =>
    member.isRunning && retryText(TeamMemberCliScope.of(context, member.sessionId)) != null
    ? c.fg2
    : memberStateColor(c, member);
