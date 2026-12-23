// 側欄「团队协作」底下成員列的右鍵（觸控長按）選單，屏蔽瀏覽器原生右鍵並提供三組動作：
// 1. 常用：进入会话（待啟動為启动并进入）、查看过程、标为已读／未读（修改成员名称待後端另行支援後依能力旗標加入）。
// 2. 会话管理：管理会话…、结束会话…、删除会话…（確認框照後端實際行為寫明對團隊的影響）。
// 3. 团队操作：休假…／销假、修改角色说明…、请求评价、移出成员…；統籌列另有统筹休假…／统筹销假…（跳至統籌會話團隊分頁並由統籌頁
//    自帶輸入權憑證開啟表單）／查看交接详情…。
// 休假與角色說明表單直接複用成員詳情頁（team_member_detail.dart）的共用元件，不另維護第二套校驗與說明文字。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../logic/seen.dart' show isUnread;
import '../../logic/session_manage.dart' show worktreeDeleteNote;
import '../../logic/team.dart';
import '../../state/session_requests.dart';
import '../../state/teams.dart';
import '../../state/workspace.dart';
import '../../ui/context_menu.dart';
import '../../ui/icon.dart';
import '../../ui/sheet.dart';
import '../../ui/toast.dart';
import '../session/addon_field.dart' show fieldAddonsFor;
import 'team_member_detail.dart' show TeamMemberRolePromptEditor, TeamMemberVacationForm;
import 'team_member_process.dart' show openTeamMemberProcess;
import 'team_ops.dart';

/// 結束團隊成員會話的確認框說明（對照後端 `server/src/teams.rs` 與 `server/src/teams/notice.rs`）。
///
/// [isLeadershipSeat] 為 `null` 表示角色不明（例如 `/teams` 尚未返回且會話清單未帶角色欄位），改用不判定統籌或一般成員的中性說明。
String teamMemberEndConfirmTextFor({required String displayName, required bool? isLeadershipSeat}) =>
    switch (isLeadershipSeat) {
      true => '结束「$displayName」的会话？CLI 进程会立即终止，保留的输出仍可查看；结束后成员进展将暂存，统筹恢复后送达；向团队发送消息时将自动恢复统筹。',
      false => '结束「$displayName」的会话？CLI 进程会立即终止，保留的输出仍可查看；进行中的任务将暂停并通知统筹，后续可恢复原对话。',
      null => '结束「$displayName」的会话？CLI 进程会立即终止，保留的输出仍可查看；相关团队协作或进行中的任务将受影响，后续可恢复原对话。',
    };

/// 結束團隊成員會話的確認框說明。
String teamMemberEndConfirmText(TeamMember member) =>
    teamMemberEndConfirmTextFor(displayName: member.displayName, isLeadershipSeat: member.isLeadershipSeat);

/// 刪除團隊成員會話的確認框說明（對照後端 `server/src/teams.rs` `forget_session`）。
///
/// [isLeadershipSeat] 為 `null` 表示角色不明，改用不判定統籌或一般成員的中性說明。
String teamMemberDeleteConfirmTextFor({
  required String displayName,
  required bool? isLeadershipSeat,
  required Session session,
}) {
  final running = session.running ? '会先结束 CLI 进程；' : '';
  final worktree = worktreeDeleteNote(session);
  return switch (isLeadershipSeat) {
    true => '删除「$displayName」的会话？$running统筹将回到待启动状态，下次收到消息时重新启动。CLI 自己的对话记录不受影响。$worktree',
    false => '删除「$displayName」的会话？$running成员将回到待启动状态，下次收到消息或任务时重新启动；进行中的任务将暂停并通知统筹。CLI 自己的对话记录不受影响。$worktree',
    null => '删除「$displayName」的会话？$running该团队成员席位将回到待启动状态，下次收到消息或任务时重新启动；相关团队协作或进行中的任务将受影响。CLI 自己的对话记录不受影响。$worktree',
  };
}

/// 刪除團隊成員會話的確認框說明。
String teamMemberDeleteConfirmText(TeamMember member, Session session) => teamMemberDeleteConfirmTextFor(
  displayName: member.displayName,
  isLeadershipSeat: member.isLeadershipSeat,
  session: session,
);

/// 降級（`/teams` 未返回）簡易團隊成員列的右鍵選單項目。
///
/// 與完整成員列保持同一子集：提供进入会话、标为已读／未读、管理会话…，以及帶團隊影響說明的结束会话…與删除会话…；
/// 不放不適用於團隊會話的置顶、重命名、选择多个與隐藏。後端會話清單未帶 `teamRole` 時角色不明，確認框改用中性說明。
List<MenuEntry> fallbackTeamMemberMenuEntries({
  required Session session,
  required String memberLabel,
  required String? activeId,
  required FutureOr<void> Function() onEnterSession,
  bool projectRemoving = false,
  FutureOr<void> Function(bool markRead)? onToggleRead,
  FutureOr<void> Function()? onManageSession,
  FutureOr<void> Function()? onEndSession,
  FutureOr<void> Function()? onDeleteSession,
}) {
  final items = <MenuEntry>[];
  final bool? isLeadershipSeat = switch (session.teamRole?.trim()) {
    'leader' || 'acting_leader' => true,
    'member' => false,
    _ => null,
  };

  // ── 1. 常用 ──
  items.add(
    MenuEntry(
      id: 'team-enter',
      label: '进入会话',
      icon: TapIcon.arrowUpRight,
      note: projectRemoving ? '所属项目正在移除' : null,
      disabled: projectRemoving,
      run: onEnterSession,
    ),
  );
  if (session.running && session.cli?.state == 'idle' && session.id != activeId && onToggleRead != null) {
    final unread = isUnread(session);
    items.add(
      unread
          ? MenuEntry(id: 'team-read', label: '标为已读', icon: TapIcon.checkCheck, run: () => onToggleRead(true))
          : MenuEntry(id: 'team-unread', label: '标为未读', icon: TapIcon.circleDot, run: () => onToggleRead(false)),
    );
  }

  // ── 2. 会话管理 ──
  var sessionSectionStarted = false;
  void addSessionEntry(MenuEntry entry) {
    items.add(sessionSectionStarted ? entry : entry.copyWith(separated: items.isNotEmpty));
    sessionSectionStarted = true;
  }

  if (onManageSession != null) {
    addSessionEntry(
      MenuEntry(id: 'team-manage', label: '管理会话…', icon: TapIcon.slidersHorizontal, run: onManageSession),
    );
  }
  if (session.running && onEndSession != null) {
    addSessionEntry(
      MenuEntry(
        id: 'team-end',
        label: '结束会话…',
        icon: TapIcon.power,
        danger: MenuDanger(
          confirm: teamMemberEndConfirmTextFor(displayName: memberLabel, isLeadershipSeat: isLeadershipSeat),
          action: '结束',
        ),
        run: onEndSession,
      ),
    );
  }
  if (onDeleteSession != null) {
    addSessionEntry(
      MenuEntry(
        id: 'team-delete',
        label: '删除会话…',
        icon: TapIcon.trash2,
        danger: MenuDanger(
          confirm: teamMemberDeleteConfirmTextFor(
            displayName: memberLabel,
            isLeadershipSeat: isLeadershipSeat,
            session: session,
          ),
          action: session.running ? '结束并删除' : '删除',
        ),
        run: onDeleteSession,
      ),
    );
  }

  return items;
}

/// 移出團隊成員的確認框說明（對照後端 `server/src/teams.rs` `remove_member`）。
String teamMemberRemoveConfirmText(TeamMember member) =>
    '将「${member.displayName}」移出团队？移除后不再接收团队任务，进行中的任务仍挂在其名下；其会话不会结束，之后会回到项目文件夹。';

/// 可經由統籌會話團隊分頁發起統籌休假／銷假的當值統籌會話 ID（照工作區 `_leaderSession` 與當值統籌運行規則）。
///
/// 統籌休假／銷假需要統籌會話串流的輸入權憑證（`page`、`ownerKey`）且統籌須處於執行中；
/// 當值統籌尚未啟動、會話不在清單或已結束時回傳 null。
String? leaderLeaveTargetSessionId(TeamSummary team, List<Session> sessions) {
  final leader = team.connectedLeaderMember;
  if (leader == null || leader.isStandby || leader.sessionId.startsWith('pending:')) return null;
  if (!team.members.any((member) => member.reportsActivity)) return null;
  if (isEffectiveLeaderSessionEnded(team, sessions: sessions)) return null;
  return sessions.any((item) => item.id == leader.sessionId && item.running) ? leader.sessionId : null;
}

/// 組裝側欄團隊成員列的右鍵選單項目（純建構函式，便於元件測試核對不同成員型態的選單與確認文案）。
List<MenuEntry> teamMemberMenuEntries({
  required TeamSummary team,
  required TeamMember member,
  required Session? session,
  required String? activeId,
  required Map<String, dynamic> capabilities,
  required FutureOr<void> Function() onEnterSession,
  bool projectRemoving = false,
  bool projectUnavailable = false,
  FutureOr<void> Function()? onOpenProcess,
  FutureOr<void> Function(bool markRead)? onToggleRead,
  FutureOr<void> Function()? onManageSession,
  FutureOr<void> Function()? onEndSession,
  FutureOr<void> Function()? onDeleteSession,
  FutureOr<void> Function()? onOpenVacation,
  FutureOr<void> Function()? onEndVacation,
  FutureOr<void> Function()? onOpenLeaderLeave,
  FutureOr<void> Function()? onOpenLeaderReturn,
  FutureOr<void> Function(String termId)? onOpenLeaderHandoffDetail,
  String? lastLeaderTermId,
  FutureOr<void> Function()? onEditRolePrompt,
  FutureOr<void> Function()? onRequestReview,
  FutureOr<void> Function()? onRemoveMember,
}) {
  final items = <MenuEntry>[];
  final started = !member.isStandby && !member.sessionId.startsWith('pending:');

  // ── 1. 常用 ──
  final enterDisabled = projectRemoving || (!started && projectUnavailable);
  final enterHint = projectRemoving
      ? '所属项目正在移除'
      : (!started && projectUnavailable)
      ? '所属项目已移除'
      : null;
  items.add(
    MenuEntry(
      id: 'team-enter',
      label: started ? '进入会话' : '启动并进入',
      icon: TapIcon.arrowUpRight,
      hint: enterHint,
      disabled: enterDisabled,
      run: onEnterSession,
    ),
  );
  if (started && onOpenProcess != null) {
    items.add(MenuEntry(id: 'team-process', label: '查看过程', icon: TapIcon.eye, run: onOpenProcess));
  }
  if (session != null &&
      session.running &&
      session.cli?.state == 'idle' &&
      session.id != activeId &&
      onToggleRead != null) {
    final unread = isUnread(session);
    items.add(
      unread
          ? MenuEntry(id: 'team-read', label: '标为已读', icon: TapIcon.checkCheck, run: () => onToggleRead(true))
          : MenuEntry(id: 'team-unread', label: '标为未读', icon: TapIcon.circleDot, run: () => onToggleRead(false)),
    );
  }

  // ── 2. 会话管理 ──
  var sessionSectionStarted = false;
  void addSessionEntry(MenuEntry entry) {
    items.add(
      sessionSectionStarted
          ? entry
          : MenuEntry(
              id: entry.id,
              label: entry.label,
              icon: entry.icon,
              hint: entry.hint,
              disabled: entry.disabled,
              separated: items.isNotEmpty,
              danger: entry.danger,
              run: entry.run,
            ),
    );
    sessionSectionStarted = true;
  }

  if (started && session != null) {
    if (onManageSession != null) {
      addSessionEntry(
        MenuEntry(id: 'team-manage', label: '管理会话…', icon: TapIcon.slidersHorizontal, run: onManageSession),
      );
    }
    if (session.running && onEndSession != null) {
      addSessionEntry(
        MenuEntry(
          id: 'team-end',
          label: '结束会话…',
          icon: TapIcon.power,
          danger: MenuDanger(confirm: teamMemberEndConfirmText(member), action: '结束'),
          run: onEndSession,
        ),
      );
    }
    if (onDeleteSession != null) {
      addSessionEntry(
        MenuEntry(
          id: 'team-delete',
          label: '删除会话…',
          icon: TapIcon.trash2,
          danger: MenuDanger(
            confirm: teamMemberDeleteConfirmText(member, session),
            action: session.running ? '结束并删除' : '删除',
          ),
          run: onDeleteSession,
        ),
      );
    }
  }

  // ── 3. 团队操作（已歸檔團隊或已封存卸任臨時統籌席位不提供團隊變更操作）──
  final canTeamOps = !team.archived && !member.leadershipSeatArchived;
  if (canTeamOps) {
    var teamSectionStarted = false;
    void addTeamEntry(MenuEntry entry) {
      items.add(
        teamSectionStarted
            ? entry
            : MenuEntry(
                id: entry.id,
                label: entry.label,
                icon: entry.icon,
                hint: entry.hint,
                disabled: entry.disabled,
                separated: items.isNotEmpty,
                danger: entry.danger,
                run: entry.run,
              ),
      );
      teamSectionStarted = true;
    }

    if (member.isLeadershipSeat) {
      if (teamLeaderLeaveSupported(capabilities)) {
        final vac = team.leaderVacation;
        final leaderEnded = isEffectiveLeaderSessionEnded(team);
        final recentTermId = (lastLeaderTermId != null && lastLeaderTermId.isNotEmpty)
            ? lastLeaderTermId
            : team.lastLeaderTermId;
        if (vac == null && !leaderEnded && onOpenLeaderLeave != null) {
          addTeamEntry(
            MenuEntry(id: 'team-leader-leave', label: '统筹休假…', icon: TapIcon.calendarClock, run: onOpenLeaderLeave),
          );
        } else if (vac != null && vac.isActive && !leaderEnded && onOpenLeaderReturn != null) {
          addTeamEntry(
            MenuEntry(id: 'team-leader-return', label: '统筹销假…', icon: TapIcon.calendarClock, run: onOpenLeaderReturn),
          );
        } else if (vac != null && vac.isTransitioning && onOpenLeaderHandoffDetail != null) {
          addTeamEntry(
            MenuEntry(
              id: 'team-leader-handoff',
              label: '查看交接详情…',
              icon: TapIcon.fileText,
              run: () => onOpenLeaderHandoffDetail(vac.id),
            ),
          );
        }
        if (vac == null &&
            member.isPrimaryLeader &&
            recentTermId != null &&
            recentTermId.isNotEmpty &&
            onOpenLeaderHandoffDetail != null) {
          addTeamEntry(
            MenuEntry(
              id: 'team-leader-recent-handoff',
              label: '查看最近交接详情…',
              icon: TapIcon.fileText,
              run: () => onOpenLeaderHandoffDetail(recentTermId),
            ),
          );
        }
      }
    } else if (capabilities['teamVacation'] == true) {
      if (member.isOnVacation) {
        if (onEndVacation != null) {
          addTeamEntry(
            MenuEntry(id: 'team-end-vacation', label: '销假', icon: TapIcon.calendarClock, run: onEndVacation),
          );
        }
      } else if (onOpenVacation != null) {
        addTeamEntry(MenuEntry(id: 'team-vacation', label: '休假…', icon: TapIcon.calendarClock, run: onOpenVacation));
      }
    }

    if (member.hasRolePrompt && onEditRolePrompt != null) {
      addTeamEntry(MenuEntry(id: 'team-role-prompt', label: '修改角色说明…', icon: TapIcon.fileText, run: onEditRolePrompt));
    }

    if (!member.isLeadershipSeat && capabilities['teamReviews'] == true && onRequestReview != null) {
      addTeamEntry(
        MenuEntry(
          id: 'team-review',
          label: '请求评价',
          icon: TapIcon.star,
          hint: member.pendingReview ? '等待统筹评价' : null,
          disabled: member.pendingReview,
          run: onRequestReview,
        ),
      );
    }

    if (!member.isLeadershipSeat && onRemoveMember != null) {
      addTeamEntry(
        MenuEntry(
          id: 'team-remove',
          label: '移出成员…',
          icon: TapIcon.trash2,
          danger: MenuDanger(confirm: teamMemberRemoveConfirmText(member), action: '移出成员'),
          run: onRemoveMember,
        ),
      );
    }
  }

  return items;
}

/// 在側欄成員列位置開啟團隊成員右鍵（觸控長按）選單，並複用既有的團隊控制與詳情頁表單元件。
void showTeamMemberContextMenu({
  required BuildContext context,
  required Offset at,
  required ({double left, double right})? area,
  required ServerSpace space,
  required TeamSummary team,
  required TeamMember member,
  required Session? session,
  required String? activeId,
  required ValueChanged<String> onOpenSession,
  bool Function(String sessionId)? onOpenLeaderSession,
  required ValueChanged<Session> onSelectSession,
  VoidCallback? onSelectTeam,
  ValueChanged<Session>? onManageSession,
  required Future<void> Function(Session session, bool markRead) onToggleRead,
  required Future<void> Function(Session session) onEndSession,
  required Future<void> Function(Session session) onDeleteSession,
  bool? projectRemoving,
  bool? projectUnavailable,
  String? lastLeaderTermId,
  ValueChanged<String>? onMissing,
  VoidCallback? onClosed,
}) {
  Future<T?> withTeamOps<T>(Future<T> Function(TeamController controller, TeamOps ops) action) async {
    final controller = TeamController(space: space, teamId: team.id, autoLoad: false);
    final ops = TeamOps(
      controller: controller,
      space: space,
      contextOf: () => context,
      onOpenSession: onOpenSession,
      onArchived: () {},
      onMissing: onMissing,
    );
    try {
      return await action(controller, ops);
    } finally {
      controller.dispose();
    }
  }

  final leaderTargetId = leaderLeaveTargetSessionId(team, space.sessions);

  void openLeaderSheet(String targetId, PanelRequest req) {
    final latestTeam = space.teams.where((item) => item.id == team.id).firstOrNull ?? team;
    if (leaderLeaveTargetSessionId(latestTeam, space.sessions) != targetId) return;
    SessionRequests.instance.requestPanel(targetId, req);
    var switched = false;
    try {
      if (onOpenLeaderSession != null) {
        switched = onOpenLeaderSession(targetId);
      } else {
        onOpenSession(targetId);
        switched = true;
      }
    } finally {
      if (!switched) SessionRequests.instance.clearPanel(targetId, only: req);
    }
  }

  bool isRemovingNow() =>
      space.isProjectRemoving(team.projectId) || (session != null && space.isProjectRemoving(session.projectId));
  bool isUnavailableNow() =>
      isRemovingNow() ||
      space.isProjectUnavailable(team.projectId) ||
      (session != null && space.isProjectUnavailable(session.projectId));

  final items = teamMemberMenuEntries(
    team: team,
    member: member,
    session: session,
    activeId: activeId,
    capabilities: space.capabilities,
    projectRemoving: projectRemoving ?? isRemovingNow(),
    projectUnavailable: projectUnavailable ?? isUnavailableNow(),
    onEnterSession: () async {
      if (isRemovingNow()) return;
      if (session != null) {
        onSelectSession(session);
        return;
      }
      if (!member.isStandby && !member.sessionId.startsWith('pending:')) {
        onOpenSession(member.sessionId);
        return;
      }
      if (isUnavailableNow()) return;
      await withTeamOps((_, ops) => ops.wakeMember(member, openAfter: true));
    },
    onOpenProcess: () {
      unawaited(
        openTeamMemberProcess(
          context,
          space: space,
          member: member,
          onOpenSession: onOpenSession,
          onMissing: onMissing ?? (_) {},
        ),
      );
    },
    onToggleRead: session == null ? null : (markRead) => onToggleRead(session, markRead),
    onManageSession: session == null
        ? null
        : () {
            final manage = onManageSession;
            manage == null ? onMissing?.call('管理会话') : manage(session);
          },
    onEndSession: session == null ? null : () => onEndSession(session),
    onDeleteSession: session == null ? null : () => onDeleteSession(session),
    onOpenVacation: () {
      unawaited(withTeamOps((_, ops) => _showMemberVacationSheet(context, ops: ops, member: member)));
    },
    onEndVacation: () async {
      await withTeamOps((_, ops) async {
        try {
          await ops.endMemberVacation(member);
        } catch (failure) {
          if (context.mounted) showToast(context, teamFailure(failure, '销假'));
        }
      });
    },
    // 統籌休假／銷假需要統籌會話串流的輸入權憑證，經由 SessionRequests 切進統籌會話的團隊分頁後由本頁 TeamOps 開啟；
    // 若切換到統籌會話失敗，立即清除待辦請求避免日後誤彈。
    onOpenLeaderLeave: leaderTargetId == null
        ? null
        : () => openLeaderSheet(leaderTargetId, PanelRequest.teamLeaderLeave),
    onOpenLeaderReturn: leaderTargetId == null
        ? null
        : () => openLeaderSheet(leaderTargetId, PanelRequest.teamLeaderReturn),
    onOpenLeaderHandoffDetail: (termId) {
      unawaited(withTeamOps((_, ops) => ops.openLeaderHandoffDetail(termId)));
    },
    lastLeaderTermId: lastLeaderTermId ?? team.lastLeaderTermId,
    onEditRolePrompt: () {
      unawaited(
        withTeamOps(
          (controller, ops) => _showMemberRolePromptSheet(context, controller: controller, ops: ops, member: member),
        ),
      );
    },
    onRequestReview: () => withTeamOps((_, ops) => ops.requestReviews(team, member: member)),
    onRemoveMember: () => withTeamOps((_, ops) => ops.removeMember(member)),
  );

  showContextMenu(context, x: at.dx, y: at.dy, area: area, items: items, onClose: onClosed);
}

Future<void> _showMemberRolePromptSheet(
  BuildContext context, {
  required TeamController controller,
  required TeamOps ops,
  required TeamMember member,
}) => showSheet<void>(
  context,
  title: '修改角色说明 · ${member.displayName}',
  width: 480,
  builder: (sheetCtx) => ListenableBuilder(
    listenable: controller,
    builder: (_, _) {
      final current = controller.summary?.memberBySession(member.sessionId) ?? member;
      return TeamMemberRolePromptEditor(
        member: current,
        sheetLayout: true,
        readLatestRolePrompt: () => (controller.summary?.memberBySession(member.sessionId) ?? current).rolePrompt,
        fieldAddons: fieldAddonsFor(api: controller.space.api, agent: ''),
        onSave: (text) => controller.updateRolePrompt(current.sessionId, text),
        onCancel: () {
          if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
        },
        onSaved: () {
          if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
          if (context.mounted) showToast(context, '已保存');
        },
      );
    },
  ),
);

Future<void> _showMemberVacationSheet(BuildContext context, {required TeamOps ops, required TeamMember member}) =>
    showSheet<void>(
      context,
      title: '设置休假 · ${member.displayName}',
      width: 440,
      builder: (sheetCtx) => TeamMemberVacationForm(
        member: member,
        showIntro: true,
        sheetLayout: true,
        onSubmit: (until) => ops.setMemberVacation(member, until: until),
        onCancel: () {
          if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
        },
        onSubmitted: () {
          if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
        },
      ),
    );
