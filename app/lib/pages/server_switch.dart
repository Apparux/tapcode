// 工作區範圍篩選與直連伺服器切換面板，沿用「服务器」設定的圖示、分組列與面板。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../api/address.dart' show hostOf;
import '../api/events.dart' show Link;
import '../api/models.dart' show Session;
import '../logic/pool.dart' show isLoopbackAddress;
import '../logic/seen.dart' show needsYou;
import '../logic/servers.dart';
import '../logic/session_list.dart' show visibleSessions;
import '../logic/team_session.dart' show excludeTeamSessions;
import '../platform/connect_bridge.dart' show nearbyConnectEntryVisible;
import '../state/servers.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/sheet.dart';
import 'nearby_connect.dart' show showNearbyConnect;
import 'settings/parts.dart';
import 'settings/server_settings.dart' show ServerIcon;

/// 側欄範圍篩選代表「僅目前根伺服器」的常數鍵（`null` 代表全部連接，其餘字串代表中轉伺服器 ID）。
const rootServerScope = '__root__';

/// 判斷已保存的 [Server] 紀錄是否指向本機迴路（`localhost`、`127.0.0.0/8`、`::1` 或同源本機預設空位址）。
bool isLocalServerRecord(Server server) {
  if (server.activeRoute is NearbyServerRoute || server.activeRoute is TailnetServerRoute) {
    return false;
  }
  final addr = server.connectAddress.trim().isNotEmpty ? server.connectAddress.trim() : server.address.trim();
  if (addr.isEmpty) {
    final base = Uri.base;
    if (base.scheme == 'http' || base.scheme == 'https') return isLoopbackAddress(base.origin);
    return true;
  }
  if (isLoopbackAddress(addr)) return true;
  final host = (Uri.tryParse(addr)?.host ?? '').toLowerCase();
  if (host == 'fake' && (server.name == '本机' || server.name.isEmpty)) return true;
  return false;
}

/// 判斷根 [ServerSpace] 是否確實為本機迴路服務（而非遠端直連 VPS）。
bool isLocalRootSpace(ServerSpace? space) {
  if (space == null || space.relay != null || space.direct) return false;
  final listen = (space.info?.listenAddress ?? '').trim();
  if (isLocalServerRecord(space.server)) return true;
  if (listen.isNotEmpty && isLoopbackAddress(listen) && space.server.address.trim().isEmpty) return true;
  return false;
}

/// 取得根伺服器的真實顯示名稱：遠端直連伺服器優先顯示伺服器名稱／主機名，絕不誤標為「本机」。
String rootServerDisplayName(ServerSpace? space, {Server? fallback}) {
  final isLocal = space != null ? isLocalRootSpace(space) : (fallback != null && isLocalServerRecord(fallback));
  final infoName = (space?.info?.name ?? '').trim();
  final serverName = (space?.server.name ?? fallback?.name ?? '').trim();
  final host = (space?.info?.host ?? '').trim();
  final short = shortHost(host) ?? '';
  if (isLocal) {
    if (infoName.isNotEmpty && infoName != '本机') return infoName;
    if (serverName.isNotEmpty && serverName != '本机') return serverName;
    if (short.isNotEmpty && short != '本机') return short;
    return '本机';
  }
  if (serverName.isNotEmpty && serverName != '本机') return serverName;
  if (infoName.isNotEmpty && infoName != '本机') return infoName;
  if (host.isNotEmpty && host != '本机') return host;
  final displayAddr = (space?.server.displayAddress ?? fallback?.displayAddress ?? '').trim();
  if (displayAddr.isNotEmpty) {
    final parsedHost = hostOf(displayAddr).trim();
    if (parsedHost.isNotEmpty && parsedHost != 'fake') return parsedHost;
  }
  return serverName.isNotEmpty ? serverName : '当前主机';
}

bool isDisconnectedRelaySpace(ServerSpace space) =>
    space.link == Link.disconnected || space.remote?.state == 'disconnected';

Future<Server?> showServerSwitch(
  BuildContext context,
  Servers servers, {
  Link? link,
  Workspace? workspace,
  String? serverScope,
  ValueChanged<String?>? onSelectScope,
  VoidCallback? onManageServers,
}) => showSheet<Server>(
  context,
  title: (workspace?.relays.isNotEmpty ?? false) ? '连接与工作区筛选' : '切换服务器',
  builder: (_) => ServerSwitch(
    servers: servers,
    link: link,
    workspace: workspace,
    serverScope: serverScope,
    onSelectScope: onSelectScope,
    onManageServers: onManageServers,
  ),
);

String workspaceLinkLabel(Link? link) => link == null ? '当前服务器' : groupLinks[link] ?? '已连接';

class ServerSwitch extends StatefulWidget {
  const ServerSwitch({
    super.key,
    required this.servers,
    this.link,
    this.workspace,
    this.serverScope,
    this.onSelectScope,
    this.onManageServers,
  });

  final Servers servers;
  final Link? link;
  final Workspace? workspace;
  final String? serverScope;
  final ValueChanged<String?>? onSelectScope;
  final VoidCallback? onManageServers;

  @override
  State<ServerSwitch> createState() => _ServerSwitchState();
}

class _ServerSwitchState extends State<ServerSwitch> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  ({int running, int waiting}) _countsFor(Workspace workspace, List<Session> raw) {
    final visible = excludeTeamSessions(visibleSessions(raw, null), workspace.teamIndex);
    final running = visible.where((s) => s.running).length;
    final waiting = visible.where(needsYou).length;
    return (running: running, waiting: waiting);
  }

  SettingsEntry _directEntry(Server server, {required bool current, required bool isLocal, VoidCallback? onTap}) {
    final c = TapTheme.colorsOf(context);
    final link = current ? widget.link : null;
    final icon = current && isLocal ? TapIcon.laptop : iconOf(iconIdOf(icon: server.icon));
    final statusText = server.needsReverify ? Server.reverifyMessage : (link != null ? workspaceLinkLabel(link) : null);
    final addr = server.displayAddress;
    final badge = current ? (isLocal ? '本机' : '当前直连') : '直连 · 已保存';
    final displayTitle = current && !isLocal && server.name == '本机'
        ? rootServerDisplayName(widget.workspace?.spaces.firstOrNull, fallback: server)
        : server.name;
    return SettingsEntry(
      title: displayTitle,
      badge: badge,
      meta: [?statusText, if (addr.isNotEmpty && addr != 'fake') addr],
      label: [displayTitle, badge, ?statusText, if (addr.isNotEmpty && addr != 'fake') addr].join('，'),
      icon: icon,
      iconWidget: link == null ? null : ServerIcon(icon: icon, tone: linkTone(link)),
      trailing: current ? TapIconView(TapIcon.check, size: 16, color: c.brand) : null,
      onTap: onTap,
    );
  }

  List<Widget> _buildScopeChildren(BuildContext context, Workspace workspace) {
    final c = TapTheme.colorsOf(context);
    final relays = workspace.relays;
    final rootSpace = workspace.spaces.firstOrNull;
    final current = widget.servers.active ?? rootSpace?.server;
    final isLocal = rootSpace != null ? isLocalRootSpace(rootSpace) : (current != null && isLocalServerRecord(current));
    final rootTitle = rootServerDisplayName(rootSpace, fallback: current);
    final rootBadge = isLocal ? '本机' : '当前直连';
    final rootLink = rootSpace?.link ?? widget.link;
    final rootIcon = isLocal
        ? TapIcon.laptop
        : iconOf(iconIdOf(icon: current?.icon, remoteIcon: rootSpace?.info?.icon, os: rootSpace?.info?.os));
    final connectedRelays = [
      for (final r in relays)
        if (!isDisconnectedRelaySpace(r)) r,
    ];
    final activeMachineCount = (rootSpace != null || current != null ? 1 : 0) + connectedRelays.length;
    final disconnectedCount = relays.length - connectedRelays.length;

    final allCounts = _countsFor(workspace, workspace.sessions);
    final allMeta = <String>[
      if (allCounts.waiting > 0) '${allCounts.waiting} 个待处理',
      if (allCounts.running > 0) '${allCounts.running} 个运行中',
      if (disconnectedCount > 0) '$disconnectedCount 台已断开',
      if (allCounts.waiting == 0 && allCounts.running == 0 && disconnectedCount == 0) '显示所有已连接机器的会话',
    ];
    final scope = widget.serverScope;

    final rootCounts = _countsFor(workspace, rootSpace?.sessions ?? const []);
    final rootAddr = current?.displayAddress ?? '';
    final rootMeta = <String>[
      if (current != null && current.needsReverify)
        Server.reverifyMessage
      else ...[
        if (rootCounts.waiting > 0) '${rootCounts.waiting} 个待处理',
        if (rootCounts.running > 0)
          '${rootCounts.running} 个运行中'
        else if (rootLink != null)
          workspaceLinkLabel(rootLink),
      ],
      if (rootAddr.isNotEmpty && rootAddr != 'fake') rootAddr,
    ];

    return [
      SettingsEntry(
        icon: TapIcon.layers,
        title: '全部连接（$activeMachineCount 台）',
        meta: allMeta,
        label: ['全部连接（$activeMachineCount 台）', if (scope == null) '已选', ...allMeta].join('，'),
        trailing: scope == null ? TapIconView(TapIcon.check, size: 16, color: c.brand) : const SizedBox.shrink(),
        onTap: () {
          widget.onSelectScope?.call(null);
          Navigator.of(context).pop();
        },
      ),
      SettingsEntry(
        title: rootTitle,
        badge: rootBadge,
        meta: rootMeta,
        label: [rootTitle, rootBadge, if (scope == rootServerScope) '已选', ...rootMeta].join('，'),
        icon: rootIcon,
        iconWidget: rootLink == null ? null : ServerIcon(icon: rootIcon, tone: linkTone(rootLink)),
        trailing: scope == rootServerScope
            ? TapIconView(TapIcon.check, size: 16, color: c.brand)
            : const SizedBox.shrink(),
        onTap: () {
          widget.onSelectScope?.call(rootServerScope);
          Navigator.of(context).pop();
        },
      ),
      for (final relay in relays)
        if (relay.remote case final remote?)
          () {
            final relayId = relay.group ?? remote.id;
            final off = isDisconnectedRelaySpace(relay);
            final relayCounts = _countsFor(workspace, relay.sessions);
            final waiting = relayCounts.waiting > 0 ? relayCounts.waiting : remote.waiting;
            final meta = <String>[
              if (off)
                '已断开 · 点击连接'
              else if (relay.link == Link.denied || remote.state == 'unauthorized')
                '登录已失效'
              else if (relay.link == Link.offline || remote.state == 'offline')
                '连接中断'
              else ...[
                if (waiting > 0) '$waiting 个待处理',
                if (relayCounts.running > 0) '${relayCounts.running} 个运行中' else '已连接',
              ],
            ];
            final icon = serverIcon(remote);
            final selected = scope == relayId;
            return SettingsEntry(
              title: remote.name,
              badge: '中转',
              meta: meta,
              label: [remote.name, '中转', if (selected) '已选', ...meta].join('，'),
              icon: icon,
              iconWidget: ServerIcon(icon: icon, tone: linkTone(relay.link)),
              trailing: selected ? TapIconView(TapIcon.check, size: 16, color: c.brand) : const SizedBox.shrink(),
              onTap: () async {
                if (off) {
                  Navigator.of(context).pop();
                  await workspace.setConnection(relayId, true);
                  if (!isDisconnectedRelaySpace(relay)) {
                    widget.onSelectScope?.call(relayId);
                  }
                  return;
                }
                widget.onSelectScope?.call(relayId);
                Navigator.of(context).pop();
              },
            );
          }(),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final workspace = widget.workspace;
    final relays = workspace?.relays ?? const <ServerSpace>[];
    final current = widget.servers.active;
    final others = widget.servers.list.where((server) => server.id != current?.id).toList();
    final rootSpace = workspace?.spaces.firstOrNull;
    final isLocalRoot = rootSpace != null
        ? isLocalRootSpace(rootSpace)
        : (current != null && isLocalServerRecord(current));

    Widget buildBody() => SingleChildScrollView(
      controller: _scroll,
      padding: EdgeInsets.all(20 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16 * k,
        children: [
          if (workspace != null && relays.isNotEmpty)
            SettingsSection(
              title: '当前工作区筛选',
              note: '仅筛选侧栏显示的服务器范围，不影响后台运行与提醒。',
              children: _buildScopeChildren(context, workspace),
            )
          else if (current != null)
            SettingsSection(
              title: '当前工作区',
              children: [_directEntry(current, current: true, isLocal: isLocalRoot)],
            ),
          if (current != null && current.needsReverify)
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                if (current.activeRoute is NearbyServerRoute && nearbyConnectEntryVisible())
                  TapButton(
                    label: '重新验证',
                    primary: true,
                    onPressed: () => showNearbyConnect(
                      context,
                      servers: widget.servers,
                      initialRemember: widget.servers.remembered(current.id),
                      onConnect: (_, _) {},
                      onConnectWithProof: (updated, remember, proof) {
                        unawaited(widget.servers.add(updated, remember: remember, proof: proof));
                      },
                    ),
                  ),
                if (current.manualRoute != null && current.activeRoute is! ManualServerRoute)
                  TapButton(
                    label: '改用原网址',
                    onPressed: () async {
                      await widget.servers.selectRoute(current.id, 'manual');
                      if (context.mounted) await Navigator.of(context).maybePop();
                    },
                  ),
              ],
            ),
          if (others.isNotEmpty)
            SettingsSection(
              title: '切换至其他直连服务器',
              note: '点击即切换，正在运行的任务、草稿与凭据均保留。',
              children: [
                for (final server in others)
                  _directEntry(
                    server,
                    current: false,
                    isLocal: isLocalServerRecord(server),
                    onTap: () => Navigator.of(context).pop(server),
                  ),
              ],
            )
          else if (relays.isEmpty && widget.onManageServers == null)
            const SettingsSection(card: false, note: '尚未保存其他服务器。可在「设置 → 本设备 → 已保存的服务器」添加直接连接。', children: []),
          if (widget.onManageServers case final manage?)
            SettingsSection(
              children: [
                SettingsEntry(
                  icon: TapIcon.plus,
                  title: '添加或管理服务器…',
                  add: true,
                  label: '添加或管理服务器',
                  onTap: () {
                    Navigator.of(context).pop();
                    manage();
                  },
                ),
              ],
            ),
        ],
      ),
    );

    if (workspace == null) return buildBody();
    return ListenableBuilder(listenable: workspace, builder: (context, _) => buildBody());
  }
}
