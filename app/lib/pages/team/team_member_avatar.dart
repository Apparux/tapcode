// 團隊成員的頭像：把成員（或只知道會話 ID 的地方）換成 ui/member_avatar.dart 要的編號與席位。
import 'package:flutter/widgets.dart';

import '../../logic/member_color.dart';
import '../../logic/team.dart';
import '../../theme/theme.dart';
import '../../ui/member_avatar.dart';
import 'team_member_status.dart' show TeamMemberQuotaScope;

/// 會話所屬的團隊摘要：呼叫端沒有時，從團隊頁提供的伺服器找（各處都用同一份名冊取號，顏色才會一致）。
TeamSummary? _teamOf(BuildContext context, String sessionId) => context
    .getInheritedWidgetOfExactType<TeamMemberQuotaScope>()
    ?.space
    ?.teams
    .where((team) => team.memberBySession(sessionId) != null)
    .firstOrNull;

/// 會話所屬席位的固定顏色：統籌席位（[isLeader]）用主題的品牌色，其餘照名冊取號（[TeamSummary.colorIndexOf]），
/// 沒有名冊時用成員自己帶的 [colorIndex]。都看不出來（已移出的成員、尚未讀到摘要）時是說明灰，不隨便挑一個顏色，免得認成別人。
Color teamSeatColor(
  BuildContext context,
  String sessionId,
  TeamSummary? team, {
  bool isLeader = false,
  int? colorIndex,
  bool left = false,
}) {
  final theme = TapTheme.of(context);
  if (left) return theme.colors.mutedFg;
  final roster = team ?? _teamOf(context, sessionId);
  final leader = isLeader || (roster?.memberBySession(sessionId)?.isAnyLeadershipSeat ?? false);
  final index = roster?.colorIndexOf(sessionId) ?? colorIndex;
  if (!leader && index == null) return theme.colors.mutedFg;
  return memberColor(colorIndex: index, isLeader: leader, dark: theme.dark, brandColor: theme.colors.brand);
}

/// 成員的固定顏色（見 [teamSeatColor]）。
Color teamMemberColor(BuildContext context, TeamMember member, TeamSummary? team) =>
    teamSeatColor(context, member.sessionId, team, isLeader: member.isAnyLeadershipSeat, colorIndex: member.colorIndex);

/// 成員頭像；[surface] 是頭像底下的底色（省略時用主題的表面色）。
class TeamMemberAvatar extends StatelessWidget {
  const TeamMemberAvatar({super.key, required this.member, this.team, required this.size, this.surface});

  final TeamMember member;
  final TeamSummary? team;
  final double size;
  final Color? surface;

  @override
  Widget build(BuildContext context) => MemberAvatar(
    agent: member.agent,
    size: size,
    isLeader: member.isAnyLeadershipSeat,
    color: teamMemberColor(context, member, team),
    surface: surface,
  );
}

/// 只知道會話 ID 與 CLI 的地方（面板的統計、分支改動、時間線）用的成員頭像。
class TeamSeatAvatar extends StatelessWidget {
  const TeamSeatAvatar({
    super.key,
    required this.sessionId,
    required this.agent,
    required this.team,
    required this.size,
    this.isLeader = false,
    this.colorIndex,
    this.left = false,
    this.surface,
  });

  final String sessionId;
  final String agent;
  final TeamSummary? team;
  final double size;
  final bool isLeader;
  final int? colorIndex;
  final bool left;
  final Color? surface;

  @override
  Widget build(BuildContext context) {
    final roster = left ? null : (team ?? _teamOf(context, sessionId));
    final leader = !left && (isLeader || (roster?.memberBySession(sessionId)?.isAnyLeadershipSeat ?? false));
    return MemberAvatar(
      agent: agent,
      size: size,
      isLeader: leader,
      color: teamSeatColor(context, sessionId, team, isLeader: isLeader, colorIndex: colorIndex, left: left),
      surface: surface,
    );
  }
}
