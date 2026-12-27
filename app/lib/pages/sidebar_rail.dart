// 電腦上收起會話欄之後，左邊留一排按鈕（參考 ChatGPT、Codex 收起的側欄），不整個藏起來。對應 web/src/SidebarRail.tsx
// 與 styles.css 的 .sidebar-rail、.rail-group、.rail-button、.rail-sessions：
// - 最上面一格空著，給固定在左上角的展開鍵（工作區畫的，不在這裡）。
// - 上面一組：新会话、搜索、定时任务、历史对话、插件；圖示跟展開時快捷列的同一個位置（中心離左緣 24）。
// - 中間：置頂與還在跑的會話（logic/rail.dart），一個一個 CLI 圖示，右下角狀態點，有新回覆時右上角一個小點，
//   看著的那一個淡淡的品牌色底；放不下時最後一格是「+N」（點了展開會話欄）。
// - 最下面：本機有新版本時的更新鍵（品牌色的雲朵、淡品牌色底，名稱照 noticeLabel；點了打開設定的「关于与更新」）、連線
//   狀態、本机、用量统计、设置，跟展開時底部那一列的設定對齊（原生版的客户端有新版本時設定鍵右上角一個小點）。網頁端另有「已部署新版本，点一下重新载入」那一顆（頁面換前端用的），
//   App 不是那台給的頁面，沒有這一顆。
// - 滑鼠停著時由 DeskIconButton 附帶的 TitleTip 浮出項目、標題與狀態說明。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';

import '../api/events.dart';
import '../api/models.dart';
import '../logic/format.dart';
import '../logic/rail.dart';
import '../logic/seen.dart';
import '../logic/session_order.dart' show lastActive;
import '../logic/team.dart' show TeamSummary, teamWatchdogSupported;
import '../logic/team_session.dart'
    show FallbackTeamGroup, excludeTeamSessions, fallbackTeamGroups, teamFolderDisplayName;
import '../logic/title.dart';
import '../logic/update.dart';
import '../platform/window_chrome.dart';
import '../state/client_update.dart';
import '../state/notice_feeds.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import '../ui/agent_icon.dart';
import '../ui/context_menu.dart' show BrowserContextMenuGuard, MenuDanger, MenuEntry, overlayPoint, showContextMenu;
import '../ui/controls.dart' show mix;
import '../ui/glyph.dart';
import '../ui/harness_theme.dart';
import '../ui/icon.dart';
import '../ui/key_focus.dart' show RingStyle;
import '../ui/notch_frame.dart';
import '../ui/pixel_seam.dart';
import '../ui/state_mark.dart';
import '../ui/theme_surface.dart';
import '../ui/toast.dart' show showToast;
import '../ui/ui_scale.dart';
import 'sidebar.dart' show DeskIconButton, railRing;
import 'sidebar_notices.dart' show SettingsUpdateHint;

/// 那一排的寬度：剛好放下左上角的展開鍵，左右各 8（`--rail-w`）。
const railWidth = 48 * desktopPx;

/// 一格的高度與間隔（`--hit` 與 gap 1）。
const _cell = 32 * desktopPx;
const _gap = 1 * desktopPx;

/// 會話那一格的高：圖示下面一行短名。
const _tall = 42 * desktopPx;

class SidebarRail extends StatelessWidget {
  const SidebarRail({
    super.key,
    required this.workspace,
    required this.activeId,
    required this.now,
    required this.onSelect,
    required this.onExpand,
    required this.onNew,
    required this.onMissing,
    this.onHistory,
    this.onSettings,
    this.onUpdates,
    this.onSwitchServer,
    this.activeTeamId,
    this.onSelectTeam,
    this.inboxCount = 0,
    this.onCloseSession,
  });

  final String? activeTeamId;
  final ValueChanged<TeamSummary>? onSelectTeam;

  /// 定時任務收件箱待看數量（大於 0 時在鬧鐘按鈕右上角顯示圓點角標）。
  final int inboxCount;

  /// 從窄軌道右鍵關閉會話頁籤（CLI 繼續運行）。
  final ValueChanged<String>? onCloseSession;

  final Workspace workspace;
  final String? activeId;
  final int now;
  final ValueChanged<Session> onSelect;
  final VoidCallback onExpand;
  final VoidCallback onNew;
  final ValueChanged<String> onMissing;

  /// 歷史對話：打開新会话頁的「历史对话」（本機有這個功能時才有這一格）。沒給時先提示。
  final VoidCallback? onHistory;

  /// 打開設定。沒給時先提示。
  final VoidCallback? onSettings;
  final VoidCallback? onSwitchServer;

  /// 本機有新版可以更新時多一顆按鈕，點了打開設定的「关于与更新」；沒給時沒有這一顆。
  final VoidCallback? onUpdates;

  Future<void> _callSession(
    BuildContext context,
    Session session,
    Future<void> Function(ServerSpace space, String path) action,
  ) async {
    final space = workspace.spaceOf(session.id);
    if (space == null) return;
    final path = '/sessions/${Uri.encodeComponent(session.id)}';
    try {
      await action(space, path);
    } catch (_) {
      if (context.mounted) showToast(context, '操作失败，请重试', close: '关闭提示');
    }
  }

  void _openSessionMenu(BuildContext context, Session session, Offset globalPos) {
    final pinned = (session.pinnedAt ?? 0) != 0;
    final running = session.status == 'running';
    final unread = session.id != activeId && isUnread(session);
    final entries = <MenuEntry>[
      MenuEntry(id: 'open', label: '切换到此会话', icon: TapIcon.arrowRight, run: () => onSelect(session)),
      MenuEntry(
        id: 'pin',
        label: pinned ? '取消置顶' : '置顶',
        icon: pinned ? TapIcon.pinOff : TapIcon.pin,
        run: () => _callSession(
          context,
          session,
          (space, path) => pinned ? space.api.delete<Object?>('$path/pin') : space.api.put<Object?>('$path/pin'),
        ),
      ),
      if (running && session.cli?.state == 'idle' && session.id != activeId)
        MenuEntry(
          id: 'read',
          label: unread ? '标为已读' : '标为未读',
          icon: unread ? TapIcon.checkCheck : TapIcon.circleDot,
          run: () => _callSession(
            context,
            session,
            (space, path) => unread ? space.api.post<Object?>('$path/seen') : space.api.delete<Object?>('$path/seen'),
          ),
        ),
      if (onCloseSession != null)
        MenuEntry(
          id: 'close',
          label: running ? '关闭标签（继续运行）' : '关闭标签',
          icon: TapIcon.x,
          separated: true,
          run: () => onCloseSession!(session.id),
        ),
      if (running)
        MenuEntry(
          id: 'end',
          label: '结束会话…',
          icon: TapIcon.power,
          separated: onCloseSession == null,
          danger: const MenuDanger(confirm: '结束 CLI 进程？进程会立即终止，保留的输出仍可查看。', action: '结束进程'),
          run: () => _callSession(context, session, (space, path) => space.api.post<Object?>('$path/terminate')),
        ),
    ];
    final at = overlayPoint(context, globalPos);
    showContextMenu(context, x: at.dx, y: at.dy, items: entries);
  }

  Widget _divider(TapColors c) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5 * desktopPx),
    child: Center(
      child: SizedBox(
        width: _cell - 12 * desktopPx,
        height: 1,
        child: ColoredBox(color: c.sidebarBorder),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 右緣的接縫對齊實體像素畫（ui/pixel_seam.dart）；Container 照舊留 1 的位置。
    // 底與右緣的線由外框畫時（ui/notch_frame.dart），這裡是透明的，位置照留。
    final framed = NotchScope.of(context) != null;
    const clear = Color(0x00000000);
    final seam = Border(right: BorderSide(color: framed ? clear : c.sidebarBorder));
    final mac = defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;
    final sessions = excludeTeamSessions(railSessions(workspace.sessions, activeId), workspace.teamIndex);
    final pinnedSessions = [
      for (final s in sessions)
        if ((s.pinnedAt ?? 0) != 0) s,
    ];
    final runningSessions = [
      for (final s in sessions)
        if ((s.pinnedAt ?? 0) == 0) s,
    ];
    final teams = onSelectTeam == null ? const <TeamSummary>[] : workspace.teams;
    final fallbackTeams = onSelectTeam == null
        ? const <FallbackTeamGroup>[]
        : fallbackTeamGroups(workspace.sessions, workspace.teams, activeId: activeId);
    final hasTeams = teams.isNotEmpty || fallbackTeams.isNotEmpty;
    final link = workspace.spaces.isEmpty ? Link.connecting : workspace.spaces.first.link;
    final host = workspace.spaces.isEmpty ? '' : workspace.spaces.first.server.name;
    final relayErrorCount = workspace.spaces
        .skip(1)
        .where((s) => s.link == Link.offline || s.link == Link.denied)
        .length;
    final relayDenied = workspace.spaces.skip(1).any((s) => s.link == Link.denied);
    // Mac 版有紅黃綠時，外框已在上方畫出 46 高的頂列左端銜接塊，此處不再重複空出頂部留白，使快捷圖示與展開側欄等高對齊。
    final topPad = (WindowChrome.leadingOf(context) > 0 ? 0 : 44) * desktopPx;
    final rail = BrowserContextMenuGuard(
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        child: Container(
          width: railWidth,
          // 上面空 44 給展開鍵；設定的中心離底邊 23.5，跟展開時底部那一列的設定一樣。
          padding: EdgeInsets.fromLTRB(8 * desktopPx, topPad, 0, (23.5 - 16) * desktopPx),
          // `.sidebar-rail` 的 --sidebar-bg（主題包可以是漸層或圖檔）。
          decoration: surfaceDecoration(
            context,
            paint: ThemePaints.of(context).sidebar,
            color: framed ? clear : c.sidebarBg,
            border: PixelSeams.placeholder(seam),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Column(
                spacing: _gap,
                children: [
                  DeskIconButton(
                    ring: railRing(context),
                    icon: TapIcon.squarePen,
                    label: '新会话',
                    color: NotchScope.of(context) == null ? c.brand : c.fg2,
                    onTap: onNew,
                  ),
                  DeskIconButton(
                    icon: TapIcon.search,
                    label: '搜索（${mac ? '⌘K' : 'Ctrl K'}）',
                    onTap: () => onMissing('搜索'),
                  ),
                  DeskIconButton(
                    ring: railRing(context),
                    icon: TapIcon.alarmClock,
                    label: inboxCount > 0 ? '定时任务（$inboxCount 条待查看）' : '定时任务',
                    onTap: () => onMissing('定时任务'),
                    child: inboxCount > 0
                        ? Stack(
                            clipBehavior: Clip.none,
                            children: [
                              TapIconView(TapIcon.alarmClock, size: 16 * desktopPx, color: c.mutedFg),
                              Positioned(
                                right: -2 * desktopPx,
                                top: -2 * desktopPx,
                                child: Container(
                                  width: 6 * desktopPx,
                                  height: 6 * desktopPx,
                                  decoration: BoxDecoration(
                                    color: c.brand,
                                    shape: BoxShape.circle,
                                    boxShadow: [BoxShadow(color: c.sidebarBg, spreadRadius: 1.5)],
                                  ),
                                ),
                              ),
                            ],
                          )
                        : null,
                  ),
                  if (workspace.spaces.firstOrNull?.capabilities['history'] == true)
                    DeskIconButton(
                      ring: railRing(context),
                      icon: TapIcon.history,
                      label: '历史对话',
                      onTap: onHistory ?? () => onMissing('历史对话'),
                    ),
                  DeskIconButton(
                    ring: railRing(context),
                    icon: TapIcon.puzzle,
                    label: '插件',
                    onTap: () => onMissing('插件'),
                  ),
                ],
              ),
              // 中間的團隊、置頂與執行中會話：上方縮緊為 12px（附一條細線隔開快捷按鈕），支援滾輪微滾與 200ms 右側暖紙預覽卡。
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 12 * desktopPx, bottom: 8 * desktopPx),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: _cell,
                        child: Center(
                          child: SizedBox(
                            width: _cell - 12 * desktopPx,
                            height: 1,
                            child: ColoredBox(color: c.sidebarBorder),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6 * desktopPx),
                      Expanded(
                        child: ScrollConfiguration(
                          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.only(bottom: 4 * desktopPx),
                            child: SizedBox(
                              width: _cell,
                              child: Column(
                                spacing: _gap,
                                children: [
                                  for (final team in teams) _teamButton(context, c, team),
                                  for (final group in fallbackTeams) _fallbackTeamButton(context, c, group),
                                  if (hasTeams && (pinnedSessions.isNotEmpty || runningSessions.isNotEmpty))
                                    _divider(c),
                                  for (final session in pinnedSessions)
                                    HarnessTheme(
                                      agent: session.agent,
                                      child: Builder(
                                        builder: (ctx) => _session(ctx, TapTheme.colorsOf(ctx), session, pinned: true),
                                      ),
                                    ),
                                  if (pinnedSessions.isNotEmpty && runningSessions.isNotEmpty) _divider(c),
                                  for (final session in runningSessions)
                                    HarnessTheme(
                                      agent: session.agent,
                                      child: Builder(
                                        builder: (ctx) => _session(ctx, TapTheme.colorsOf(ctx), session, pinned: false),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              // 網頁版部署了新版（網頁端 SidebarRail.tsx 的 ready）：一顆重新載入的鍵，在更新鍵上面。
              _ClientUpdateButton(update: ClientUpdate.instance),
              // 更新鍵在最下面那一組的最上面（沒有可以更新的時候不佔位置，跟下面隔 1）。
              if ((onUpdates, workspace.spaces.firstOrNull) case (final open?, final local?))
                _UpdateButton(
                  feed: updateFeedOf(local.api, backendId: local.server.id),
                  now: now,
                  onTap: open,
                ),
              Column(
                spacing: _gap,
                children: [
                  // 連線狀態（`.rail-link`）：附中轉異常角標。
                  if ((onSwitchServer, workspace.servers.active) case (final open?, final server?))
                    DeskIconButton(
                      ring: railRing(context),
                      icon: TapIcon.server,
                      label: relayErrorCount > 0
                          ? '切换服务器：${server.name}（$relayErrorCount 台连接异常）'
                          : '切换服务器：${server.name}',
                      onTap: open,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          TapIconView(TapIcon.server, size: 16 * desktopPx, color: c.mutedFg),
                          Positioned(
                            right: -2 * desktopPx,
                            bottom: -1 * desktopPx,
                            child: LinkDot(link, size: 5 * desktopPx),
                          ),
                          if (relayErrorCount > 0)
                            Positioned(
                              right: -2 * desktopPx,
                              top: -2 * desktopPx,
                              child: Container(
                                width: 6 * desktopPx,
                                height: 6 * desktopPx,
                                decoration: BoxDecoration(
                                  color: relayDenied ? c.destructive : c.warning,
                                  shape: BoxShape.circle,
                                  boxShadow: [BoxShadow(color: c.sidebarBg, spreadRadius: 1.5)],
                                ),
                              ),
                            ),
                        ],
                      ),
                    )
                  else
                    Semantics(
                      label:
                          '执行机器 $host ${switch (link) {
                            Link.online => '已连接',
                            Link.connecting => '正在连接',
                            _ => '未连接',
                          }}${relayErrorCount > 0 ? '（$relayErrorCount 台连接异常）' : ''}',
                      child: SizedBox(
                        width: _cell,
                        height: 24 * desktopPx,
                        child: Center(
                          child: Stack(
                            clipBehavior: Clip.none,
                            children: [
                              LinkDot(link),
                              if (relayErrorCount > 0)
                                Positioned(
                                  right: -4 * desktopPx,
                                  top: -3 * desktopPx,
                                  child: Container(
                                    width: 5 * desktopPx,
                                    height: 5 * desktopPx,
                                    decoration: BoxDecoration(
                                      color: relayDenied ? c.destructive : c.warning,
                                      shape: BoxShape.circle,
                                      boxShadow: [BoxShadow(color: c.sidebarBg, spreadRadius: 1)],
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  if (workspace.spaces.isNotEmpty)
                    DeskIconButton(
                      ring: railRing(context),
                      icon: TapIcon.cpu,
                      label: '本机',
                      onTap: () => onMissing('本机'),
                    ),
                  DeskIconButton(
                    ring: railRing(context),
                    icon: TapIcon.chartColumn,
                    label: '用量统计',
                    onTap: () => onMissing('用量统计'),
                  ),
                  // 原生版的客户端有新版本時右上角一個小點（sidebar_notices.dart）。
                  SettingsUpdateHint(
                    feed: switch (workspace.spaces.firstOrNull) {
                      final local? => updateFeedOf(local.api, backendId: local.server.id),
                      null => null,
                    },
                    unit: desktopPx,
                    ring: c.sidebarBg,
                    builder: (label) => DeskIconButton(
                      ring: railRing(context),
                      icon: TapIcon.settings,
                      label: label,
                      onTap: onSettings ?? () => onMissing('设置'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    return PixelSeams(border: seam, child: rail);
  }

  Widget _teamButton(BuildContext context, TapColors c, TeamSummary team) {
    final teamSpace = workspace.spaces.where((s) => s.teams.any((t) => t.id == team.id)).firstOrNull;
    final folderName = teamSpace == null
        ? null
        : teamFolderDisplayName(
            projectId: team.projectId,
            projects: teamSpace.projects,
            projectsLoaded: teamSpace.projectsLoaded,
          );
    final alerts = team.alertCountFor(watchdogEnabled: teamWatchdogSupported(teamSpace?.capabilities ?? const {}));
    final teamLabel = folderName != null ? '团队协作：${team.name} · $folderName' : '团队协作：${team.name}';
    final statusLine = alerts > 0 ? '$alerts 项待处理' : '${team.members.length} 位成员';
    return _RailPreview(
      title: team.name,
      subtitle: folderName,
      status: statusLine,
      statusColor: alerts > 0 ? (team.stats.blockedTasks > 0 ? c.destructive : c.warning) : c.mutedFg,
      leading: TapIconView(TapIcon.messagesSquare, size: 14 * desktopPx, color: c.brand),
      child: _mark(
        active: activeTeamId == team.id,
        child: DeskIconButton(
          ring: railRing(context),
          icon: TapIcon.messagesSquare,
          label: teamLabel,
          tip: '',
          background: activeTeamId == team.id && NotchScope.of(context) == null ? c.brandSoft : null,
          color: activeTeamId == team.id ? c.brand : c.fg2,
          onTap: () => onSelectTeam!(team),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              TapIconView(
                TapIcon.messagesSquare,
                size: 16 * desktopPx,
                color: activeTeamId == team.id ? c.brand : c.fg2,
              ),
              if (alerts > 0)
                Positioned(
                  right: -2 * desktopPx,
                  top: -2 * desktopPx,
                  child: Container(
                    width: 6 * desktopPx,
                    height: 6 * desktopPx,
                    decoration: BoxDecoration(
                      color: team.stats.blockedTasks > 0 ? c.destructive : c.warning,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _fallbackTeamButton(BuildContext context, TapColors c, FallbackTeamGroup group) {
    final groupSpace = workspace.spaces.where((s) => s.group == group.server).firstOrNull;
    final folderName = groupSpace == null
        ? null
        : teamFolderDisplayName(
            projectId: group.projectId,
            projects: groupSpace.projects,
            projectsLoaded: groupSpace.projectsLoaded,
          );
    final groupLabel = folderName != null ? '团队协作：${group.teamName} · $folderName' : '团队协作：${group.teamName}';
    return _RailPreview(
      title: group.teamName,
      subtitle: folderName,
      status: group.summaryText,
      statusColor: group.waitingCount > 0 ? c.warning : c.mutedFg,
      leading: TapIconView(TapIcon.messagesSquare, size: 14 * desktopPx, color: c.brand),
      child: _mark(
        active: activeTeamId == group.teamId,
        child: DeskIconButton(
          ring: railRing(context),
          icon: TapIcon.messagesSquare,
          label: groupLabel,
          tip: '',
          background: activeTeamId == group.teamId && NotchScope.of(context) == null ? c.brandSoft : null,
          color: activeTeamId == group.teamId ? c.brand : c.fg2,
          onTap: () => onSelect(group.primarySession),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              TapIconView(
                TapIcon.messagesSquare,
                size: 16 * desktopPx,
                color: activeTeamId == group.teamId ? c.brand : c.fg2,
              ),
              if (group.waitingCount > 0)
                Positioned(
                  right: -2 * desktopPx,
                  top: -2 * desktopPx,
                  child: Container(
                    width: 6 * desktopPx,
                    height: 6 * desktopPx,
                    decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 一個會話：CLI 圖示、右下角四階狀態點，有新回覆時右上角一個小點，支援右鍵選單與 200ms 暖紙浮卡預覽。
  Widget _session(BuildContext context, TapColors c, Session session, {required bool pinned}) {
    final active = session.id == activeId;
    final unread = !active && isUnread(session);
    final title = displayTitle(session);
    final project = workspace.projects.where((item) => item.id == session.projectId).firstOrNull?.name;
    final status = rowStatus(session, now, unread);
    final statusText = status?.text ?? '';
    final stateEnum = sessionState(session, now);
    final state = GlyphState.values.byName(stateEnum.name);
    final busy = isSessionBusy(session, now);
    final time = relativeTime(lastActive(session), now);
    final statusColor = switch (status?.tone) {
      RowTone.attention => c.warning,
      RowTone.busy => c.brand,
      RowTone.done => c.brand,
      _ => c.mutedFg,
    };
    // 看著的那一個的底色上，狀態點外圈的顏色（`color-mix(in oklch, var(--brand) 14%, var(--sidebar-bg))`）。
    final tone = NotchScope.of(context);
    final ring = active ? (tone?.page ?? mix(c.brand, 0.14, c.sidebarBg)) : c.sidebarBg;
    return _RailPreview(
      title: title,
      time: time,
      subtitle: [if (pinned) '已置顶', if (project != null && project.isNotEmpty) project].join(' · '),
      status: statusText.isNotEmpty ? statusText : (stateLabels[stateEnum] ?? ''),
      statusColor: statusColor,
      leading: AgentIcon(session.agent, size: 14 * desktopPx),
      glyph: StateGlyph(state, busy: busy),
      onSecondaryTapUp: (details) => _openSessionMenu(context, session, details.globalPosition),
      child: _mark(
        active: active,
        child: DeskIconButton(
          ring: RingStyle(offset: 1, color: c.brandFill),
          icon: TapIcon.squareTerminal,
          label: statusText.isEmpty ? title : '$title · $statusText',
          tip: '',
          background: active && tone == null ? c.brandSoft : null,
          height: _tall,
          onTap: () => onSelect(session),
          child: SizedBox(
            width: _cell,
            height: _tall,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: 0,
                  right: 0,
                  top: 6 * desktopPx,
                  child: Center(child: AgentIcon(session.agent, size: 15 * desktopPx)),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 4 * desktopPx,
                  child: Text(
                    railShort(title),
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.clip,
                    textAlign: TextAlign.center,
                    style: TapText.sans(
                      10.2143,
                      height: 13,
                      weight: active ? FontWeight.w600 : FontWeight.w400,
                      color: active || busy || unread || status?.tone == RowTone.attention ? c.fg : c.fg2,
                    ),
                  ),
                ),
                // 用外框時記號在圖示右上方自己的一格，不疊在圖示上；安靜的會話沒有記號。
                if (tone != null)
                  Positioned(
                    right: -1 * desktopPx,
                    top: 4 * desktopPx,
                    child: StateMark(markOf(session, now, unread: unread), size: 9 * desktopPx),
                  )
                else
                  Positioned(
                    right: 5 * desktopPx,
                    top: 15 * desktopPx,
                    child: Container(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        boxShadow: [BoxShadow(color: ring, spreadRadius: 2)],
                      ),
                      child: StateGlyph(state, busy: busy),
                    ),
                  ),
                if (unread && tone == null)
                  Positioned(
                    top: 4 * desktopPx,
                    right: 4 * desktopPx,
                    child: Container(
                      width: 6 * desktopPx,
                      height: 6 * desktopPx,
                      decoration: BoxDecoration(
                        color: c.brand,
                        shape: BoxShape.circle,
                        boxShadow: [BoxShadow(color: c.sidebarBg, spreadRadius: 2)],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 正在看的那一格：由外框的線圍出來（ui/notch_frame.dart）。
  Widget _mark({required bool active, required Widget child}) =>
      NotchAnchor(slot: NotchSlot.row, active: active, child: child);
}

/// 窄軌道 200ms 懸停右側暖紙浮卡預覽，並承載右鍵選單觸發。
class _RailPreview extends StatefulWidget {
  const _RailPreview({
    required this.title,
    this.time,
    this.subtitle,
    required this.status,
    required this.statusColor,
    required this.leading,
    this.glyph,
    this.onSecondaryTapUp,
    required this.child,
  });

  final String title;
  final String? time;
  final String? subtitle;
  final String status;
  final Color statusColor;
  final Widget leading;
  final Widget? glyph;
  final GestureTapUpCallback? onSecondaryTapUp;
  final Widget child;

  @override
  State<_RailPreview> createState() => _RailPreviewState();
}

class _RailPreviewState extends State<_RailPreview> {
  Timer? _timer;
  OverlayEntry? _entry;

  void _enter() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 200), _show);
  }

  void _hide() {
    _timer?.cancel();
    _timer = null;
    _entry?.remove();
    _entry = null;
  }

  void _show() {
    if (!mounted || _entry != null) return;
    final overlay = Overlay.maybeOf(context);
    final box = context.findRenderObject() as RenderBox?;
    if (overlay == null || box == null || !box.hasSize) return;
    final offset = box.localToGlobal(Offset.zero);
    final screen = MediaQuery.sizeOf(context);
    const cardHeight = 74 * desktopPx;
    final top = math.max(8.0, math.min(offset.dy - 4 * desktopPx, screen.height - cardHeight - 12));
    final left = railWidth + 8 * desktopPx;
    final openedTheme = context.dependOnInheritedWidgetOfExactType<TapTheme>();
    _entry = OverlayEntry(
      builder: (ctx) {
        Widget card(BuildContext themeCtx) {
          final theme = TapTheme.of(themeCtx);
          final c = theme.colors;
          final dark = theme.dark;
          return IgnorePointer(
            child: Container(
              width: 232 * desktopPx,
              padding: const EdgeInsets.symmetric(horizontal: 11 * desktopPx, vertical: 8 * desktopPx),
              decoration: BoxDecoration(
                color: c.panelBg,
                border: Border.all(color: c.border, width: desktopPx),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * desktopPx),
                boxShadow: [
                  BoxShadow(
                    color: dark ? const Color(0x52000000) : const Color(0x181F1D18),
                    blurRadius: 14 * desktopPx,
                    offset: const Offset(0, 4 * desktopPx),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 4 * desktopPx,
                children: [
                  Row(
                    spacing: 6 * desktopPx,
                    children: [
                      widget.leading,
                      Expanded(
                        child: Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(12.0, height: 16.5, weight: FontWeight.w600, color: c.fg),
                        ),
                      ),
                      if (widget.time case final t? when t.isNotEmpty)
                        Text(
                          t,
                          style: TapText.sans(
                            10.4,
                            height: 14.0,
                            color: c.mutedFg,
                          ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                        ),
                    ],
                  ),
                  if (widget.subtitle case final sub? when sub.isNotEmpty)
                    Text(
                      sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(10.6, height: 14.5, color: c.mutedFg),
                    ),
                  if (widget.status.isNotEmpty)
                    Row(
                      spacing: 5 * desktopPx,
                      children: [
                        ?widget.glyph,
                        Expanded(
                          child: Text(
                            widget.status,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(11.0, height: 15.0, color: widget.statusColor),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          );
        }

        final content = openedTheme != null && ctx.dependOnInheritedWidgetOfExactType<TapTheme>() == null
            ? openedTheme.copyWith(child: Builder(builder: card))
            : card(ctx);
        return Positioned(left: left, top: top, child: content);
      },
    );
    overlay.insert(_entry!);
  }

  @override
  void dispose() {
    _hide();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => _enter(),
    onExit: (_) => _hide(),
    child: Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _hide(),
      child: widget.onSecondaryTapUp == null
          ? widget.child
          : GestureDetector(
              behavior: HitTestBehavior.translucent,
              onSecondaryTapUp: (details) {
                _hide();
                widget.onSecondaryTapUp!(details);
              },
              child: widget.child,
            ),
    ),
  );
}

/// 網頁版部署了新版、這一頁還沒換時的重新載入鍵（`.rail-button.is-update`，RefreshCw）：跟更新鍵同一種樣子；沒有新版時不佔位置。
class _ClientUpdateButton extends StatelessWidget {
  const _ClientUpdateButton({required this.update});

  final ClientUpdate update;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: update,
    builder: (context, _) {
      if (!update.ready) return const SizedBox.shrink();
      final c = TapTheme.colorsOf(context);
      return Padding(
        padding: const EdgeInsets.only(bottom: _gap),
        child: DeskIconButton(
          ring: railRing(context),
          icon: TapIcon.refreshCw,
          label: '新版网页客户端已就绪，点击重新加载（草稿将保留）',
          color: c.brand,
          background: c.brandSoft,
          steady: true,
          onTap: update.reload,
        ),
      );
    },
  );
}

/// 本機有新版本時的更新鍵（`.rail-button.is-update`）：品牌色的雲朵、淡品牌色的底，滑過時照樣；沒有可以更新的時候不佔位置。
/// 照會話欄底部那一行同一份摘要（lib/state/notice_feeds.dart，有人聽時才定時讀）。
class _UpdateButton extends StatelessWidget {
  const _UpdateButton({required this.feed, required this.now, required this.onTap});

  final UpdateFeed feed;

  /// 現在（上一次沒成功的提示留一天，照它算）。
  final int now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: feed,
    builder: (context, _) {
      final state = feed.notice(now);
      if (state is NoticeNone) return const SizedBox.shrink();
      final c = TapTheme.colorsOf(context);
      return Padding(
        padding: const EdgeInsets.only(bottom: _gap),
        child: DeskIconButton(
          ring: railRing(context),
          icon: TapIcon.cloudDownload,
          label: noticeLabel(state, channel: feed.summary?.channel),
          color: c.brand,
          background: c.brandSoft,
          steady: true,
          onTap: onTap,
        ),
      );
    },
  );
}
