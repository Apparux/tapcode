// 側欄「团队协作」分組標題列與團隊列的右鍵（觸控長按）選單。
// 與一般會話列、成員列右鍵選單維持同一套風格與分段結構，全部串接既有團隊功能，不新增後端接口：
// 1. 「团队协作」標題列：新建团队协作…。
// 2. 完整團隊列：打开团队、查看面板（需後端支援 teamDashboard 且統籌會話已啟動）、折叠／展开成员；
//    分隔線後為重命名、团队设置…；分隔線後為归档团队…（僅歸檔，保留成員會話並比照「团队设置」預設清理已合併的 worktree）。
// 3. 簡易團隊列（`/teams` 未返回時）：打开团队、折叠／展开成员。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../logic/team.dart';
import '../../state/session_requests.dart';
import '../../state/teams.dart';
import '../../state/workspace.dart';
import '../../ui/context_menu.dart';
import '../../ui/icon.dart';
import '../../ui/toast.dart';
import 'team_ops.dart';

/// 側欄右鍵僅歸檔團隊的確認框說明（對照 `TeamManageSheet` 的「仅归档团队」預設行為：保留成員會話並清理已合併的 worktree）。
String teamArchiveConfirmText(TeamSummary team) =>
    '归档团队「${team.name}」？成员会话保留在侧栏中，已合并且无未提交改动的 worktree 分支将自动清理（运行中成员与未合并改动保留）；如需同时结束全部成员会话，请在「团队设置」中操作。';

/// 可直達「面板」分頁的統籌會話 ID（對照工作區 `_leaderSession` 規則）。
///
/// 當值統籌已啟動、後端會投影成員回覆且該會話存在於清單中時回傳其 ID；否則回傳 null。
String? teamDashboardTargetSessionId(TeamSummary team, List<Session> sessions) {
  final leader = team.connectedLeaderMember;
  if (leader == null || leader.isStandby || leader.sessionId.startsWith('pending:')) return null;
  if (!team.members.any((member) => member.reportsActivity)) return null;
  return sessions.any((item) => item.id == leader.sessionId) ? leader.sessionId : null;
}

/// 組裝側欄「团队协作」分組標題列的右鍵選單項目。
List<MenuEntry> teamsHeaderMenuEntries({VoidCallback? onNewTeam}) => [
  if (onNewTeam != null) MenuEntry(id: 'teams-new', label: '新建团队协作…', icon: TapIcon.plus, run: onNewTeam),
];

/// 組裝側欄完整團隊列的右鍵選單項目（純建構函式，便於元件測試核對各情境的項目與確認文案）。
List<MenuEntry> teamGroupMenuEntries({
  required TeamSummary team,
  required bool folded,
  required Map<String, dynamic> capabilities,
  VoidCallback? onOpenTeam,
  VoidCallback? onOpenDashboard,
  VoidCallback? onToggleFold,
  VoidCallback? onRename,
  FutureOr<void> Function()? onOpenSettings,
  FutureOr<void> Function()? onArchive,
}) {
  final items = <MenuEntry>[];

  // ── 1. 常用 ──
  if (onOpenTeam != null) {
    items.add(MenuEntry(id: 'team-open', label: '打开团队', icon: TapIcon.arrowUpRight, run: onOpenTeam));
  }
  if (capabilities['teamDashboard'] == true && onOpenDashboard != null) {
    items.add(MenuEntry(id: 'team-dashboard', label: '查看面板', icon: TapIcon.chartColumn, run: onOpenDashboard));
  }
  if (onToggleFold != null) {
    items.add(
      MenuEntry(
        id: 'team-toggle-fold',
        label: folded ? '展开成员' : '折叠成员',
        icon: folded ? TapIcon.chevronDown : TapIcon.chevronUp,
        run: onToggleFold,
      ),
    );
  }

  // ── 2. 管理（已歸檔團隊不提供變更操作）──
  if (!team.archived) {
    var manageSectionStarted = false;
    void addManageEntry(MenuEntry entry) {
      items.add(manageSectionStarted ? entry : entry.copyWith(separated: items.isNotEmpty));
      manageSectionStarted = true;
    }

    if (onRename != null) {
      addManageEntry(MenuEntry(id: 'team-rename', label: '重命名', icon: TapIcon.pencilLine, run: onRename));
    }
    if (onOpenSettings != null) {
      addManageEntry(
        MenuEntry(id: 'team-manage', label: '团队设置…', icon: TapIcon.slidersHorizontal, run: onOpenSettings),
      );
    }

    // ── 3. 歸檔 ──
    if (onArchive != null) {
      items.add(
        MenuEntry(
          id: 'team-archive',
          label: '归档团队…',
          icon: TapIcon.archive,
          separated: items.isNotEmpty,
          danger: MenuDanger(confirm: teamArchiveConfirmText(team), action: '归档团队'),
          run: onArchive,
        ),
      );
    }
  }

  return items;
}

/// 組裝 `/teams` 未返回時簡易團隊列的右鍵選單項目。
List<MenuEntry> fallbackTeamGroupMenuEntries({
  required bool folded,
  bool projectRemoving = false,
  VoidCallback? onOpenTeam,
  VoidCallback? onToggleFold,
}) => [
  if (onOpenTeam != null)
    MenuEntry(
      id: 'team-open',
      label: '打开团队',
      icon: TapIcon.arrowUpRight,
      disabled: projectRemoving,
      note: projectRemoving ? '所属项目正在移除' : null,
      run: onOpenTeam,
    ),
  if (onToggleFold != null)
    MenuEntry(
      id: 'team-toggle-fold',
      label: folded ? '展开成员' : '折叠成员',
      icon: folded ? TapIcon.chevronDown : TapIcon.chevronUp,
      run: onToggleFold,
    ),
];

/// 在側欄團隊列位置開啟完整團隊右鍵（觸控長按）選單。
void showTeamGroupContextMenu({
  required BuildContext context,
  required Offset at,
  required ({double left, double right})? area,
  required ServerSpace? space,
  required TeamSummary team,
  required List<Session> sessions,
  required bool folded,
  VoidCallback? onOpenTeam,
  bool Function(String sessionId)? onOpenLeaderSession,
  required ValueChanged<String> onOpenSession,
  required VoidCallback onToggleFold,
  VoidCallback? onRename,
  VoidCallback? onArchived,
  ValueChanged<String>? onMissing,
  VoidCallback? onClosed,
}) {
  final dashboardSid = space != null && space.capabilities['teamDashboard'] == true
      ? teamDashboardTargetSessionId(team, sessions)
      : null;

  void openDashboard(String targetId) {
    final teamSpace = space;
    if (teamSpace == null || teamSpace.capabilities['teamDashboard'] != true) return;
    final latestTeam = teamSpace.teams.where((item) => item.id == team.id).firstOrNull ?? team;
    if (teamDashboardTargetSessionId(latestTeam, teamSpace.sessions) != targetId) return;
    SessionRequests.instance.requestPanel(targetId, PanelRequest.teamDashboard);
    var switched = false;
    try {
      if (onOpenLeaderSession != null) {
        switched = onOpenLeaderSession(targetId);
      } else if (onOpenTeam != null) {
        onOpenTeam();
        switched = true;
      } else {
        onOpenSession(targetId);
        switched = true;
      }
    } finally {
      if (!switched) SessionRequests.instance.clearPanel(targetId, only: PanelRequest.teamDashboard);
    }
  }

  Future<void> openSettings() async {
    final teamSpace = space;
    if (teamSpace == null) return;
    final controller = TeamController(space: teamSpace, teamId: team.id, autoLoad: false);
    final ops = TeamOps(
      controller: controller,
      space: teamSpace,
      contextOf: () => context,
      onOpenSession: onOpenSession,
      onArchived: () => onArchived?.call(),
      onMissing: onMissing,
    );
    try {
      await ops.openManageSheet(team);
    } finally {
      controller.dispose();
    }
  }

  Future<void> archiveTeam() async {
    final teamSpace = space;
    if (teamSpace == null) return;
    final controller = TeamController(space: teamSpace, teamId: team.id, autoLoad: false);
    try {
      // 比照 TeamManageSheet「仅归档团队」預設行為，保留成員會話並自動清理已合併的 worktree 分支。
      final report = await controller.archive(terminateSessions: false, cleanupMergedWorktrees: true);
      if (report == null) return;
      if (context.mounted) {
        final text = archiveResultText(report);
        showToast(context, text.title, note: text.note, duration: const Duration(seconds: 6));
      }
      onArchived?.call();
    } finally {
      controller.dispose();
    }
  }

  final items = teamGroupMenuEntries(
    team: team,
    folded: folded,
    capabilities: space?.capabilities ?? const {},
    onOpenTeam: onOpenTeam,
    onOpenDashboard: dashboardSid == null ? null : () => openDashboard(dashboardSid),
    onToggleFold: onToggleFold,
    onRename: space == null ? null : onRename,
    onOpenSettings: space == null ? null : () => unawaited(openSettings()),
    onArchive: space == null ? null : archiveTeam,
  );
  if (items.isEmpty) {
    onClosed?.call();
    return;
  }
  showContextMenu(context, x: at.dx, y: at.dy, area: area, items: items, onClose: onClosed);
}
