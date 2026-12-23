// 設定「访问与连接 → 服务器与连接」（SectionId.servers）：
// 統一管理三層連線關係，消除舊版四頁分散與「本机」詞義衝突：
// 1. 「当前连接的主工作区」：標記「当前连接」與模式膠囊（「本机内核」僅限迴環／本機服務，其餘為「此设备直连」），優先顯示伺服器端自訂名稱並在改名時雙向同步，整合「改名与图示」與「退出登录」；
// 2. 「多机同屏 · 中转服务器」：經當前主機代為連接，側邊欄同時顯示會話與提醒，所有已登入設備共享，明確標記「中转」；
// 3. 「此设备保存的其他直连服务器」（原生直連端）：僅保存在當前設備，點擊切換主工作區，明確標記「直连」；
// 4. 統一「+ 添加服务器」彈層：頂部二選一模式卡（「此设备直连」／「经当前主机中转」），下方「访问令牌」（雙模式皆附眼睛顯隱切換）與「配对码 / 扫码」分段切換，並具備 127.0.0.1 掃碼覆寫防護。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/address.dart';
import '../../api/api.dart';
import '../../api/events.dart' show Link;
import '../../logic/access_token.dart';
import '../../logic/agent_kinds.dart' show isShell;
import '../../logic/backend_info.dart';
import '../../logic/compat.dart';
import '../../logic/devices.dart' show dayText;
import '../../logic/pair_link.dart';
import '../../logic/servers.dart';
import '../../logic/settings_nav.dart' show SectionId, agentLabel;
import '../../platform/connect_bridge.dart' show nearbyConnectEntryVisible;
import '../../platform/local_service.dart' show LocalService;
import '../../state/servers.dart';
import '../../state/sign_in.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/pairing_code_boxes.dart';
import '../../ui/css_lines.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import '../../ui/secret_eye.dart' show SecretController;
import '../../ui/sheet.dart';
import '../../ui/ui_scale.dart';
import '../login.dart' show PairPhone;
import '../nearby_connect.dart' show showNearbyConnect;
import '../qr_scan.dart';
import 'appearance_page.dart' show SectionOpener;
import 'device_page.dart' show signOut;
import 'parts.dart';
import 'settings.dart';
import 'tailscale_picker.dart';

String _localIcon(BackendInfo info) => info.icon ?? defaultIcon(info.os);

ServerTone _localTone(Link link) => switch (link) {
  Link.offline => ServerTone.offline,
  Link.denied => ServerTone.denied,
  _ => ServerTone.online,
};

List<String> _localMeta(BackendInfo info) => [
  ?systemText(info.os, info.arch),
  if (info.version case final version? when version.isNotEmpty) 'Tap-Code $version',
];

String _stateText(RemoteServer server) {
  final pairing = server.pairing;
  if (pairing != null) return pairing.error ?? serverStates['pairing']!;
  if (server.state == 'offline' && (server.error ?? '').isNotEmpty) return '无法连接：${server.error}';
  return serverStates[server.state] ?? server.state;
}

bool _isLocalKernelServer(Server server) {
  final addr = server.address.trim();
  if (addr.isEmpty) return LocalService.supported;
  return isLoopbackHost(addr);
}

String _resolveActiveWorkspaceName(Server current, BackendInfo info) {
  final serverCustom = info.name?.trim();
  if (serverCustom != null && serverCustom.isNotEmpty) return serverCustom;
  final saved = current.name.trim();
  if (saved.isNotEmpty && saved != '本机') return saved;
  final host = info.host?.trim();
  if (host != null && host.isNotEmpty) return host;
  if (current.displayAddress.isNotEmpty) return hostOf(current.displayAddress);
  return saved.isNotEmpty ? saved : '当前主工作区';
}

/// 當前根伺服器的中轉伺服器清單（`/servers`）。
class _ServerList extends ChangeNotifier {
  _ServerList(this.controller) {
    final pushed = controller.local.remoteSnapshots.value;
    if (pushed != null) list = [...pushed];
    controller.local.remoteSnapshots.addListener(_onPush);
    reload();
  }

  final SettingsController controller;
  List<RemoteServer>? list;
  String? error;

  RemoteServer? byId(String id) => list?.where((item) => item.id == id).firstOrNull;

  void _onPush() {
    if (_disposed) return;
    final pushed = controller.local.remoteSnapshots.value;
    if (pushed == null) return;
    list = [...pushed];
    error = null;
    notifyListeners();
  }

  Future<void> reload() async {
    try {
      final data = await controller.localApi.get<List<dynamic>>('/servers');
      list = [
        for (final item in data)
          if (item is Map) RemoteServer.fromJson(item.cast<String, dynamic>()),
      ];
      error = null;
    } catch (failure) {
      error = '$failure';
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> changed() async {
    if (controller.local.wsServers) return;
    await reload();
    unawaited(controller.workspace.reloadServers());
  }

  var _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    controller.local.remoteSnapshots.removeListener(_onPush);
    super.dispose();
  }
}

/// 相容舊呼叫端轉向：已整併至 [ServerSettings]。
class SavedServersPage extends StatelessWidget {
  const SavedServersPage({super.key, this.initial});

  final String? initial;

  @override
  Widget build(BuildContext context) => ServerSettings(initial: initial);
}

class ServerSettings extends StatefulWidget {
  const ServerSettings({super.key, this.initial});

  /// 直接開啟指定中轉伺服器或已保存直連伺服器的詳情頁。
  final String? initial;

  @override
  State<ServerSettings> createState() => _ServerSettingsState();
}

class _ServerSettingsState extends State<ServerSettings> {
  late final _servers = _ServerList(SettingsScope.read(context));
  var _openedInitial = false;
  var _askingSignOut = false;
  var _leaving = false;

  @override
  void initState() {
    super.initState();
    _servers.addListener(_tryOpenInitial);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _tryOpenInitial();
    });
  }

  @override
  void dispose() {
    _servers.removeListener(_tryOpenInitial);
    _servers.dispose();
    super.dispose();
  }

  void _tryOpenInitial() {
    final id = widget.initial;
    if (_openedInitial || id == null || !mounted) return;
    final controller = SettingsScope.read(context);
    if (controller.allowDirectConnect &&
        controller.servers.list.any((s) => s.id == id && s.id != controller.servers.active?.id)) {
      _openedInitial = true;
      unawaited(_openDirect(id));
      return;
    }
    if (_servers.list == null) return;
    final relay = _servers.byId(id);
    if (relay != null) {
      _openedInitial = true;
      unawaited(_openRelayServer(relay));
    }
  }

  Future<void> _openRelayServer(RemoteServer server) => showSheet<void>(
    context,
    title: server.name,
    builder: (_) => SettingsScope(
      controller: SettingsScope.read(context),
      child: _ServerSheet(list: _servers, id: server.id),
    ),
  );

  Future<void> _openDirect(String id) {
    final controller = SettingsScope.read(context);
    final name = controller.servers.list.where((server) => server.id == id).firstOrNull?.name;
    return showSheet<void>(
      context,
      title: name ?? '直连服务器',
      builder: (_) => SettingsScope(
        controller: controller,
        child: _DirectServerSheet(id: id, list: _servers),
      ),
    );
  }

  Future<void> _openSwitchConfirm(Server target) {
    final controller = SettingsScope.read(context);
    return showSheet<void>(
      context,
      title: '切换服务器',
      builder: (sheetContext) => SettingsScope(
        controller: controller,
        child: _SwitchDirectSheet(
          id: target.id,
          onManage: () {
            Navigator.of(sheetContext).pop();
            if (mounted) unawaited(_openDirect(target.id));
          },
        ),
      ),
    );
  }

  Future<void> _openUnifiedAdd({required bool initialDirect}) => showSheet<void>(
    context,
    title: '添加服务器',
    builder: (_) => SettingsScope(
      controller: SettingsScope.read(context),
      child: _UnifiedAddServerSheet(list: _servers, initialDirect: initialDirect),
    ),
  );

  Future<void> _openRootIdentity(SettingsController controller, String title) {
    final rootOffline =
        !controller.local.loaded &&
        (controller.local.link == Link.offline ||
            controller.local.link == Link.denied ||
            controller.local.link == Link.disconnected);
    if (controller.allowDirectConnect && (rootOffline || controller.local.link == Link.denied)) {
      return _openDirect(controller.local.server.id);
    }
    return showSheet<void>(
      context,
      title: title,
      builder: (_) => SettingsScope(controller: controller, child: const _LocalSheet()),
    );
  }

  Future<void> _toggleRelayConnection(RemoteServer server) async {
    final controller = SettingsScope.read(context);
    final off = server.state == 'disconnected';
    try {
      await controller.localApi.put<Object?>('/servers/${Uri.encodeComponent(server.id)}/connection', {
        'connected': off,
      });
      await _servers.changed();
    } catch (_) {}
  }

  Future<void> _confirmSignOut(SettingsController controller) async {
    if (_leaving) return;
    setState(() => _leaving = true);
    await signOut(controller);
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final info = controller.localInfo ?? const BackendInfo();
    final current = controller.local.server;
    final rootTitle = _resolveActiveWorkspaceName(current, info);
    final isLocalKernel = _isLocalKernelServer(current);
    final modePillLabel = isLocalKernel ? '本机内核' : '此设备直连';
    final currentAddress = current.displayAddress;
    final denied = controller.local.link == Link.denied;
    final rootOffline =
        !controller.local.loaded &&
        (controller.local.link == Link.offline ||
            controller.local.link == Link.denied ||
            controller.local.link == Link.disconnected);
    final currentCompat = assessServerCompat(
      compat: info.compat,
      protocolVersion: info.protocolVersion,
      coreVersion: info.version,
      isWeb: !controller.allowDirectConnect,
    );
    final currentBadge = currentCompat.pillLabel.isNotEmpty ? currentCompat.pillLabel : '当前连接';
    final activeId = controller.servers.active?.id ?? current.id;
    final otherDirects = [
      for (final item in controller.servers.list)
        if (item.id != activeId) item,
    ];
    final opener = SectionOpener.of(context);

    return ListenableBuilder(
      listenable: Listenable.merge([_servers, controller.servers]),
      builder: (context, _) {
        final relays = _servers.list;
        return SettingsSections(
          children: [
            if (controller.viewingRelay)
              Container(
                padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
                decoration: BoxDecoration(
                  color: c.brandSoft,
                  border: Border.all(
                    color: mix(c.brand, 0.4, c.border, space: MixSpace.oklab),
                    width: k,
                  ),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                child: Wrap(
                  spacing: 10 * k,
                  runSpacing: 8 * k,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '正在查看中转服务器「${controller.viewedName ?? ''}」。切回主工作区后可管理中转连接。',
                      style: TapText.sans(12.0714, height: 18.5, color: c.fg),
                    ),
                    TapButton(label: '切回主工作区', small: true, primary: true, onPressed: () => controller.pick(null)),
                  ],
                ),
              ),

            // 第一節：當前連接的主工作區
            SettingAnchor(
              ids: const {'servers'},
              child: SettingsSection(
                title: '当前连接的主工作区',
                children: [
                  SettingsEntry(
                    iconWidget: ServerIcon(
                      icon: iconOf(current.icon ?? _localIcon(info)),
                      tone: currentCompat.isBlocked ? ServerTone.denied : _localTone(controller.local.link),
                    ),
                    title: rootTitle,
                    badge: currentBadge,
                    meta: [
                      if (denied)
                        '登录已失效，点击重新登录'
                      else if (currentCompat.isBlocked)
                        '${currentCompat.headline} · 请前往更新'
                      else if (currentCompat.isPartial)
                        '执行内核版本偏旧，部分新功能不可用'
                      else if (current.needsReverify)
                        Server.reverifyMessage
                      else if (rootOffline)
                        '当前无法连接'
                      else ...[
                        if (currentAddress.isNotEmpty) currentAddress,
                        ..._localMeta(info),
                      ],
                    ],
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 6 * k,
                      children: [
                        MetricPill(
                          text: modePillLabel,
                          tone: isLocalKernel ? MetricTone.brand : MetricTone.neutral,
                          compact: true,
                        ),
                        Opacity(opacity: 0.7, child: TapIconView(TapIcon.chevronRight, size: 16, color: c.mutedFg)),
                      ],
                    ),
                    label: '$rootTitle（$currentBadge，$modePillLabel）',
                    onTap: () => _openRootIdentity(controller, rootTitle),
                  ),
                  if (_askingSignOut)
                    Container(
                      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
                      color: mix(c.destructive, 0.05, c.bg),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 10 * k,
                        children: [
                          Text(
                            '确认退出「$rootTitle」的登录？退出后当前设备不再接收该服务器推送。',
                            style: TapText.sans(12.0714, height: 18.5, color: c.fg),
                          ),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            spacing: 8 * k,
                            children: [
                              TapButton(
                                label: '取消',
                                small: true,
                                onPressed: _leaving ? null : () => setState(() => _askingSignOut = false),
                              ),
                              ArmedDangerButton(
                                label: '确认退出',
                                onPressed: _leaving ? null : () => unawaited(_confirmSignOut(controller)),
                              ),
                            ],
                          ),
                        ],
                      ),
                    )
                  else
                    Padding(
                      padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
                      child: Wrap(
                        spacing: 8 * k,
                        runSpacing: 8 * k,
                        children: [
                          TapButton(
                            label: denied ? '重新登录与管理' : '改名与图示',
                            small: true,
                            icon: TapIcon.pencil,
                            iconSize: 13.5 * k,
                            onPressed: () => _openRootIdentity(controller, rootTitle),
                          ),
                          TapButton(
                            label: '退出登录',
                            small: true,
                            quietDanger: true,
                            onPressed: _leaving ? null : () => setState(() => _askingSignOut = true),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),

            // 第二節：多機同屏 · 中轉伺服器（直連檢視且根伺服器在線時展示）
            if (!controller.viewingRelay && !rootOffline)
              SettingAnchor(
                ids: const {'add-server'},
                child: SettingsSection(
                  title: '多机同屏 · 中转服务器',
                  subtitle: '经当前主机代为连接，侧边栏同时显示会话与提醒，所有已登录设备共享',
                  children: [
                    if (relays == null && _servers.error == null)
                      const SettingsLoading(rows: 2, inCard: true)
                    else if (relays == null)
                      SettingsEmpty('读取失败：${_servers.error}')
                    else if (relays.isEmpty)
                      const SettingsEmptyState('尚未添加中转服务器', icon: TapIcon.server)
                    else
                      for (final server in relays)
                        SettingsEntry(
                          iconWidget: ServerIcon(icon: serverIcon(server), tone: stateTone(server)),
                          title: server.name,
                          badge: '中转',
                          meta: serverMeta(server),
                          label: '${server.name}，${serverMeta(server).join('，')}',
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 6 * k,
                            children: [
                              if (server.state != 'unauthorized' && server.pairing == null)
                                TapButton(
                                  label: server.state == 'disconnected' ? '连接' : '断开',
                                  small: true,
                                  onPressed: () => unawaited(_toggleRelayConnection(server)),
                                ),
                              IconSquare(
                                icon: TapIcon.ellipsis,
                                label: '管理 ${server.name}',
                                size: 28 * k,
                                glyph: 15,
                                onTap: () => _openRelayServer(server),
                              ),
                            ],
                          ),
                          onTap: () => _openRelayServer(server),
                        ),
                    SettingsEntry(
                      icon: TapIcon.plus,
                      title: '添加服务器',
                      add: true,
                      meta: [controller.allowDirectConnect ? '可选择经当前主机中转或在此设备直连' : '经当前主机代为连接，所有已登录设备共享'],
                      onTap: () => _openUnifiedAdd(initialDirect: false),
                    ),
                  ],
                ),
              ),

            // 第三節：此設備保存的其他直連伺服器（原生直連用戶端展示）
            if (controller.allowDirectConnect)
              SettingAnchor(
                ids: const {'saved-servers', 'direct-server'},
                child: SettingsSection(
                  title: '此设备保存的其他直连服务器',
                  subtitle: '仅保存在当前设备，点击切换主工作区',
                  children: [
                    if (otherDirects.isEmpty)
                      const SettingsEmptyState('尚未在此设备保存其他直连服务器', icon: TapIcon.server)
                    else
                      for (final server in otherDirects)
                        SettingsEntry(
                          icon: server.icon == null ? TapIcon.server : iconOf(server.icon!),
                          title: server.name,
                          badge: '直连',
                          meta: [if (server.displayAddress.isNotEmpty) server.displayAddress, '点击切换主工作区'],
                          label: '${server.name}，直连，点击切换服务器',
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 6 * k,
                            children: [
                              TapButton(label: '切换连接', small: true, onPressed: () => _openSwitchConfirm(server)),
                              TapButton(label: '管理', small: true, onPressed: () => _openDirect(server.id)),
                            ],
                          ),
                          onTap: () => _openSwitchConfirm(server),
                        ),
                    SettingsEntry(
                      icon: TapIcon.plug,
                      title: '直接连接服务器',
                      add: true,
                      meta: const ['保存在当前设备，独立切换工作区'],
                      onTap: () => _openUnifiedAdd(initialDirect: true),
                    ),
                  ],
                ),
              ),

            if (opener != null && controller.canOpen(SectionId.update))
              Align(
                alignment: Alignment.centerLeft,
                child: TapTextButton(
                  label: '前往更新与维护执行内核',
                  icon: TapIcon.cloudDownload,
                  color: c.mutedFg,
                  onPressed: () {
                    opener(SectionId.update);
                    controller.highlightItem('version');
                  },
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 伺服器圖示與右下角狀態圓點。
class ServerIcon extends StatelessWidget {
  const ServerIcon({super.key, required this.icon, required this.tone});

  final TapIcon icon;
  final ServerTone tone;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final dot = switch (tone) {
      ServerTone.online => c.success,
      ServerTone.offline => c.destructiveFill,
      ServerTone.denied => c.warning,
      ServerTone.idle => c.ring,
    };
    return SizedBox(
      width: 17,
      height: 17,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          TapIconView(icon, size: 17, color: c.mutedFg),
          Positioned(
            right: -2 * k,
            bottom: -1 * k,
            child: Container(
              width: 7 * k,
              height: 7 * k,
              decoration: BoxDecoration(
                color: dot,
                shape: BoxShape.circle,
                border: Border.all(color: c.bg, width: 1.5 * k),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 彈層捲動容器（`.cred-sheet`）。
class CredScroll extends StatelessWidget {
  const CredScroll({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final media = MediaQuery.of(context);
    final bottom = media.viewInsets.bottom > 0 ? media.viewInsets.bottom : media.padding.bottom;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20 * k, 0, 20 * k, 20 * k + bottom),
      child: DefaultTextStyle.merge(
        style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
        child: CredSheet(children: children),
      ),
    );
  }
}

class _Lead extends StatelessWidget {
  const _Lead(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return CssLines(
      lineHeight: 19.3143,
      child: Text(text, style: TapText.sans(12.0714, height: 19.3143, color: c.mutedFg)),
    );
  }
}

/// 橫向按鈕列（`.inline-actions`）。
class InlineActions extends StatelessWidget {
  const InlineActions({super.key, required this.children, this.end = false});

  final List<Widget> children;
  final bool end;

  @override
  Widget build(BuildContext context) => Wrap(
    alignment: end ? WrapAlignment.end : WrapAlignment.start,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: 8 * cssPx(context),
    runSpacing: 8 * cssPx(context),
    children: children,
  );
}

/// 帶焦點控制的網址欄（與 [LabeledField] 視覺與語意完全一致，支援掃碼遇到 127.0.0.1 後自動聚焦補填，並可於標題列右側附帶 Tailscale 選擇入口）。
class _FocusableUrlField extends StatelessWidget {
  const _FocusableUrlField({
    required this.controller,
    required this.focusNode,
    this.headerTrailing,
    this.bottomPanel,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final Widget? headerTrailing;
  final Widget? bottomPanel;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Stack(
          children: [
            Semantics(
              label: '网址',
              textField: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ExcludeSemantics(
                    child: Text(
                      '网址',
                      style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
                    ),
                  ),
                  SizedBox(height: 6 * k),
                  FieldBox(
                    controller: controller,
                    focus: focusNode,
                    placeholder: 'https:// 或 192.168.1.20:3001',
                    keyboard: TextInputType.url,
                    onSubmitted: onSubmitted,
                  ),
                ],
              ),
            ),
            if (headerTrailing != null)
              Positioned(
                top: 0,
                right: 0,
                height: 17.4107,
                child: Align(alignment: Alignment.centerRight, child: headerTrailing!),
              ),
          ],
        ),
        ?bottomPanel,
      ],
    );
  }
}

/// 帶眼睛顯隱切換的訪問令牌輸入欄（直連與中轉雙模式共用）。
class _RevealableTokenField extends StatelessWidget {
  const _RevealableTokenField({required this.controller, this.onSubmitted});

  final SecretController controller;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final shown = !controller.masked;
    void toggle() => controller.masked = !controller.masked;
    return Stack(
      children: [
        LabeledField(
          label: '访问令牌',
          controller: controller,
          placeholder: '粘贴执行内核生成的访问令牌',
          mono: true,
          onSubmitted: onSubmitted,
        ),
        Positioned(
          right: 4 * k,
          bottom: 3 * k,
          width: 32 * k,
          height: 32 * k,
          child: TouchHitPad(
            minWidth: 38,
            minHeight: 38,
            child: FocusTap(
              onTap: toggle,
              radius: TapSizes.radiusSm * k,
              unit: k,
              child: Semantics(
                container: true,
                button: true,
                label: shown ? '隐藏访问令牌' : '显示访问令牌',
                excludeSemantics: true,
                onTap: toggle,
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: toggle,
                    child: ColoredBox(
                      color: c.bg,
                      child: Center(
                        child: TapIconView(shown ? TapIcon.eyeOff : TapIcon.eye, size: 15 * k, color: c.mutedFg),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 統一「+ 添加服务器」彈層（以及中轉／直連失效後的重新連接／重新登錄彈層）：
/// - 當 `allowDirectConnect` 為 true 且根伺服器可管理中轉時，頂部提供雙模式選擇卡：
///   - 「此设备直连」（保存在當前設備，獨立切換工作區）
///   - 「经当前主机中转」（保存在當前主機，側邊欄多機同屏顯示）
/// - 下方提供「访问令牌」（附眼睛顯隱切換）與「配对码 / 扫码」分段切換，並套用 [resolveScannedPairTarget] 保護。
class _UnifiedAddServerSheet extends StatefulWidget {
  const _UnifiedAddServerSheet({
    required this.list,
    required this.initialDirect,
    this.reconnectRelay,
    this.reloginDirect,
  });

  final _ServerList list;
  final bool initialDirect;
  final RemoteServer? reconnectRelay;
  final Server? reloginDirect;

  @override
  State<_UnifiedAddServerSheet> createState() => _UnifiedAddServerSheetState();
}

class _UnifiedAddServerSheetState extends State<_UnifiedAddServerSheet> {
  late final SettingsController _controller = SettingsScope.read(context);
  late final ServerSpace _local = _controller.local;

  late final _url = TextEditingController(text: widget.reloginDirect?.address ?? '');
  final _urlFocus = FocusNode();
  final _token = SecretController()..masked = true;
  final _code = TextEditingController();
  final _codeFocus = FocusNode();
  final _tailscale = TailscalePickerController();

  late bool _directMode;
  String _authTab = 'token';
  bool get _byCode => _authTab != 'token';
  var _busy = false;
  String? _error;

  /// 掃碼帶入的 32 位十六進位長配對碼（不塞入短碼輸入框，避免被 12 字元上限截斷或取消後殘留）。
  String? _scannedLongCode;

  // 直連配對／完成狀態
  var _directPairing = false;
  Server? _directDone;

  // 中轉配對／完成狀態
  ({String id, ServerPairing pairing})? _relayStarted;
  RemoteServer? _relayCurrent;
  String? _relayStatusError;
  Timer? _relayPoll;

  bool get _canChooseRelay {
    if (widget.reloginDirect != null) return false;
    if (widget.reconnectRelay != null) return true;
    if (_controller.viewingRelay) return false;
    final rootOffline =
        !_local.loaded &&
        (_local.link == Link.offline || _local.link == Link.denied || _local.link == Link.disconnected);
    return !rootOffline;
  }

  bool get _canChooseDirect => widget.reconnectRelay == null && _controller.allowDirectConnect;

  @override
  void initState() {
    super.initState();
    if (widget.reloginDirect != null) {
      _directMode = true;
    } else if (widget.reconnectRelay != null) {
      _directMode = false;
    } else if (!_canChooseRelay) {
      _directMode = true;
    } else if (!_canChooseDirect) {
      _directMode = false;
    } else {
      _directMode = widget.initialDirect;
    }
    for (final field in [_url, _token, _code]) {
      field.addListener(() {
        if (mounted) setState(() {});
      });
    }
    _local.remoteSnapshots.addListener(_syncFromPush);
    _local.addListener(_onLocalChanged);
  }

  @override
  void dispose() {
    _local.remoteSnapshots.removeListener(_syncFromPush);
    _local.removeListener(_onLocalChanged);
    _relayPoll?.cancel();
    final started = _relayStarted;
    if (started != null && !_relayDone) _cancelRelayPairing(started.id);
    _url.dispose();
    _urlFocus.dispose();
    _token.dispose();
    _code.dispose();
    _codeFocus.dispose();
    _tailscale.dispose();
    super.dispose();
  }

  Api get _api => _local.api;

  bool get _relayDone => _relayCurrent != null && (_relayStarted == null || _relayCurrent!.pairing == null);

  String? get _effectivePairingCode {
    if (_code.text.trim().isNotEmpty) {
      return resolvePairingCodeInput(_code.text);
    }
    return _scannedLongCode;
  }

  void _onLocalChanged() {
    if (_local.wsServers && _relayPoll != null) {
      _relayPoll?.cancel();
      _relayPoll = null;
    }
  }

  void _syncFromPush() {
    final started = _relayStarted;
    if (!mounted || started == null || _relayDone) return;
    final list = _local.remoteSnapshots.value;
    if (list == null) return;
    final found = list.where((item) => item.id == started.id).firstOrNull;
    if (found == null) return;
    setState(() {
      _relayCurrent = found;
      _relayStatusError = null;
    });
    if (found.pairing == null) {
      _relayPoll?.cancel();
      _relayPoll = null;
    }
  }

  Future<void> _cancelRelayPairing(String id) async {
    try {
      await _api.delete<Object?>('/servers/${Uri.encodeComponent(id)}/pairing');
    } catch (_) {}
    unawaited(widget.list.changed());
  }

  Future<void> _pollRelayStatus() async {
    final started = _relayStarted;
    if (started == null) return;
    try {
      final json = await _api.get<Map<String, dynamic>>('/servers/${Uri.encodeComponent(started.id)}');
      final current = RemoteServer.fromJson(json);
      if (!mounted) return;
      setState(() {
        _relayCurrent = current;
        _relayStatusError = null;
      });
      if (current.pairing == null) {
        _relayPoll?.cancel();
        unawaited(widget.list.changed());
      }
    } catch (failure) {
      if (mounted) setState(() => _relayStatusError = '$failure');
    }
  }

  String? _directRefusal(String id) {
    final list = _controller.servers.list;
    final target = widget.reloginDirect;
    if (target != null) return id == target.id ? null : '该网址现为另一台服务器，无法重新登录「${target.name}」。请移除后重新添加。';
    if (_controller.servers.active?.id == id) return '该网址即为当前连接的主工作区，无需重复添加。';
    final existing = list.where((item) => item.id == id).firstOrNull;
    return existing == null ? null : '当前设备已保存「${existing.name}」，无需重复添加。';
  }

  Future<void> _saveDirect(Server server) async {
    final servers = _controller.servers;
    final old = widget.reloginDirect;
    final kept = old == null ? server : server.copyWith(name: old.name, icon: old.icon);
    await servers.add(kept, remember: servers.active == null || servers.remembered(servers.active!.id));
    if (mounted) {
      setState(() {
        _busy = false;
        _directPairing = false;
        _directDone = kept;
      });
    }
  }

  static bool _phone(BuildContext context) => MediaQuery.sizeOf(context).shortestSide < 600;

  static String _signInError(Object error) => switch (error) {
    FormatException(:final message) => message,
    ApiError(status: 0) => '无法连接该网址的执行内核，请检查网址与网络',
    ApiError(:final message) => message,
    _ => '$error',
  };

  Future<void> _submit() async {
    if (_busy) return;
    if (_directMode) {
      await _submitDirect();
    } else {
      await _submitRelay();
    }
  }

  Future<void> _submitDirect() async {
    final target = widget.reloginDirect;
    final rawUrl = target?.address ?? _url.text;
    if (_byCode) {
      final code = _effectivePairingCode;
      if (code == null) return;
      final String normalized;
      try {
        normalized = normalizeAddress(rawUrl);
      } on FormatException catch (error) {
        setState(() => _error = error.message);
        return;
      }
      if (_scannedLongCode != null && _code.text.trim().isEmpty && isLoopbackHost(normalized)) {
        setState(() => _error = scannedLoopbackNeedsLanMessage);
        _urlFocus.requestFocus();
        return;
      }
      setState(() {
        _error = null;
        _directPairing = true;
      });
      return;
    }
    if (_token.text.trim().isEmpty) return;
    final token = cleanToken(_token.text);
    if (token == null) {
      setState(() => _error = '访问令牌格式有误');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final server = await signIn(
        rawUrl,
        token,
        register: true,
        phone: _phone(context),
        check: (info) {
          final refusal = _directRefusal(info.backendId);
          if (refusal != null) throw FormatException(refusal);
        },
      );
      await _saveDirect(server);
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _signInError(error);
        });
      }
    }
  }

  Future<void> _submitRelay() async {
    final server = widget.reconnectRelay;
    final code = _effectivePairingCode ?? '';
    final rawToken = _token.text.trim();
    final credentialReady = _byCode ? code.isNotEmpty : rawToken.isNotEmpty;
    if (_busy || !credentialReady || (server == null && _url.text.trim().isEmpty)) return;
    if (!_byCode && cleanToken(_token.text) == null) {
      setState(() => _error = '访问令牌格式有误');
      return;
    }
    if (server == null && isLoopbackHost(_url.text)) {
      setState(() => _error = scannedLoopbackNeedsLanMessage);
      _urlFocus.requestFocus();
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final cleanTok = _byCode ? '' : cleanToken(_token.text)!;
      final payload = _byCode
          ? {if (server == null) 'url': _url.text.trim(), 'code': code}
          : {if (server == null) 'url': _url.text.trim(), 'token': cleanTok};
      final result = server == null
          ? await _api.post<Map<String, dynamic>>('/servers', payload)
          : await _api.post<Map<String, dynamic>>('/servers/${Uri.encodeComponent(server.id)}/reconnect', payload);
      final pairing = result['pairing'];
      if (!mounted) return;
      if (!_byCode && pairing == null) {
        setState(() {
          _busy = false;
          _relayStarted = null;
          _relayCurrent = RemoteServer.fromJson(result);
          _relayStatusError = null;
        });
        unawaited(widget.list.changed());
        return;
      }
      setState(() {
        _busy = false;
        _relayStarted = (
          id: result['id'] as String,
          pairing: pairing is Map
              ? ServerPairing.fromJson(pairing.cast<String, dynamic>())
              : const ServerPairing(check: '', expiresAt: 0),
        );
      });
      if (_local.wsServers) {
        _syncFromPush();
      } else {
        unawaited(widget.list.changed());
        _relayPoll = Timer.periodic(const Duration(milliseconds: 1500), (_) => _pollRelayStatus());
      }
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$failure';
      });
    }
  }

  /// 掃碼（直連與中轉共用）：套用 [resolveScannedPairTarget] 防止二維碼中的 `127.0.0.1` 覆寫已填區域網地址或盲目連本機迴環。
  Future<void> _scan(PairScanner scan) async {
    final link = await scan(context);
    if (!mounted || _busy) return;
    if (link == null) {
      if (consumeQrManualPairingRequest()) {
        setState(() {
          _scannedLongCode = null;
          _authTab = 'code';
          _error = null;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _codeFocus.requestFocus();
        });
      }
      return;
    }
    final fixedServer = widget.reloginDirect != null || widget.reconnectRelay != null;
    if (fixedServer) {
      setState(() {
        _scannedLongCode = link.code;
        _code.clear();
        _authTab = 'code';
        _error = null;
      });
      await _submit();
      return;
    }

    final resolved = resolveScannedPairTarget(currentInput: _url.text, scanned: link);
    if (resolved.needsLanAddress) {
      setState(() {
        _url.text = '';
        _scannedLongCode = resolved.code;
        _code.clear();
        _authTab = 'code';
        _error = scannedLoopbackNeedsLanMessage;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _urlFocus.requestFocus();
      });
      return;
    }

    setState(() {
      _url.text = resolved.address;
      _scannedLongCode = resolved.code;
      _code.clear();
      _authTab = 'code';
      _error = null;
    });
    await _submit();
  }

  void _directPaired(Server server) {
    final refusal = _directRefusal(server.id);
    if (refusal != null) {
      unawaited(revokeDevice(server));
      setState(() {
        _directPairing = false;
        _error = refusal;
      });
      return;
    }
    unawaited(_saveDirect(server));
  }

  void _retryRelay() {
    final started = _relayStarted;
    _relayPoll?.cancel();
    if (started != null) _cancelRelayPairing(started.id);
    setState(() {
      _relayStarted = null;
      _relayCurrent = null;
      _relayStatusError = null;
      _error = null;
    });
  }

  Widget _modeSelector(TapColors c, double k) {
    if (!_canChooseDirect || !_canChooseRelay) return const SizedBox.shrink();
    Widget option({required bool direct, required TapIcon icon, required String title, required String subtitle}) {
      final selected = _directMode == direct;
      return Expanded(
        child: FocusTap(
          onTap: _busy
              ? null
              : () => setState(() {
                  _directMode = direct;
                  _error = null;
                }),
          radius: TapSizes.radiusMd * k,
          unit: k,
          child: Semantics(
            container: true,
            inMutuallyExclusiveGroup: true,
            checked: selected,
            button: true,
            label: '$title，$subtitle',
            excludeSemantics: true,
            onTap: _busy
                ? null
                : () => setState(() {
                    _directMode = direct;
                    _error = null;
                  }),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _busy
                  ? null
                  : () => setState(() {
                      _directMode = direct;
                      _error = null;
                    }),
              child: AnimatedContainer(
                duration: TapMotion.fast,
                padding: EdgeInsets.all(10 * k),
                decoration: BoxDecoration(
                  color: selected ? c.brandSoft : c.surface,
                  border: Border.all(color: selected ? c.brand : c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 4 * k,
                  children: [
                    Row(
                      spacing: 6 * k,
                      children: [
                        TapIconView(icon, size: 15 * k, color: selected ? c.brand : c.mutedFg),
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(
                              12.5357,
                              height: 18.5,
                              weight: FontWeight.w600,
                              color: selected ? c.brand : c.fg,
                            ),
                          ),
                        ),
                      ],
                    ),
                    Text(subtitle, style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8 * k,
      children: [
        option(direct: true, icon: TapIcon.plug, title: '此设备直连', subtitle: '保存在当前设备，独立切换工作区'),
        option(direct: false, icon: TapIcon.network, title: '经当前主机中转', subtitle: '保存在当前主机，侧边栏多机同屏显示'),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final close = Navigator.of(context).maybePop;
    final reloginDirect = widget.reloginDirect;
    final reconnectRelay = widget.reconnectRelay;
    final fixedServer = reloginDirect != null || reconnectRelay != null;

    if (_directDone case final done?) {
      return CredScroll(
        children: [
          Semantics(
            liveRegion: true,
            child: Text(
              reloginDirect != null ? '已重新登录「${done.name}」。' : '已保存「${done.name}」，在列表中点击即可切换主工作区。',
              style: TapText.sans(13, height: 19.5, color: c.success),
            ),
          ),
          InlineActions(
            children: [TapButton(label: '完成', onPressed: close)],
          ),
        ],
      );
    }

    if (_directPairing) {
      final code = _effectivePairingCode ?? '';
      return CredScroll(
        children: [
          PairPhone(
            key: ValueKey('direct:${_url.text}:$code'),
            address: reloginDirect?.address ?? _url.text,
            code: code,
            phone: _phone(context),
            bare: true,
            cancelLabel: '取消 / 修改地址',
            onCancel: () {
              setState(() {
                _directPairing = false;
                _authTab = 'code';
              });
              if (!fixedServer) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) _urlFocus.requestFocus();
                });
              }
            },
            onConnect: _directPaired,
          ),
        ],
      );
    }

    if (_relayDone) {
      return CredScroll(
        children: [
          Semantics(
            liveRegion: true,
            child: Text('已连接「${_relayCurrent!.name}」。', style: TapText.sans(13, height: 19.5, color: c.success)),
          ),
          InlineActions(
            children: [TapButton(label: '完成', onPressed: close)],
          ),
        ],
      );
    }

    final relayStarted = _relayStarted;
    final relayFailed = _relayCurrent?.pairing?.error ?? _relayStatusError;
    if (relayStarted != null) {
      if (relayFailed != null) {
        return CredScroll(
          children: [
            FormError(relayFailed),
            InlineActions(
              children: [TapButton(label: '重新填写', onPressed: _retryRelay)],
            ),
          ],
        );
      }
      final by = relayStarted.pairing.by;
      return CredScroll(
        children: [
          Text(
            '请在「${by != null && by.isNotEmpty ? by : '目标服务器'}」上核对数字并点击「允许」。该页面显示的数字应为',
            textAlign: TextAlign.center,
            style: TapText.sans(12.5357, height: 20.0571, color: c.mutedFg),
          ),
          Semantics(
            label: '核对数字 ${relayStarted.pairing.check}',
            excludeSemantics: true,
            child: Padding(
              padding: EdgeInsets.only(top: 4 * k),
              child: Text(
                relayStarted.pairing.check,
                textAlign: TextAlign.center,
                style: TapText.mono(
                  31.5714,
                  weight: FontWeight.w600,
                  color: c.fg,
                ).copyWith(letterSpacing: 31.5714 * 0.14),
              ),
            ),
          ),
          Semantics(
            liveRegion: true,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: 8 * k,
              children: [
                Spinner(size: 15, color: c.mutedFg),
                Text('等待确认…', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
              ],
            ),
          ),
          if (_url.text.trim().isNotEmpty)
            Text(
              '连接地址：${_url.text.trim()}',
              textAlign: TextAlign.center,
              style: TapText.mono(11.1429, height: 17.0, color: c.mutedFg),
            ),
          InlineActions(
            children: [TapButton(label: '取消 / 修改地址', onPressed: _retryRelay)],
          ),
        ],
      );
    }

    final scan = pairScanner;
    final hasScannedLong = _scannedLongCode != null && _code.text.trim().isEmpty;
    final urlReady = fixedServer || (_url.text.trim().isNotEmpty && !(hasScannedLong && isLoopbackHost(_url.text)));
    final credReady = _byCode ? _effectivePairingCode != null : _token.text.trim().isNotEmpty;
    final ready = !_busy && urlReady && credReady;

    final leadText = reloginDirect != null
        ? '当前设备在「${reloginDirect.name}」上的登录已失效。请填写该服务器的访问令牌或配对码重新登录。'
        : reconnectRelay != null
        ? '「${reconnectRelay.name}」上的中转登录已失效。请填写该服务器的访问令牌或配对码重新连接。'
        : _directMode
        ? '由此设备直接连接目标服务器：登录凭据仅保存在当前设备，可随时切换为主工作区。'
        : '由当前主机代为连接目标服务器：会话与提醒在侧边栏同屏分组展示，所有已登录当前主机的设备均可共享。';

    final canUseTailscale = !fixedServer && !_controller.viewingRelay && _local.link == Link.online;
    final effectiveTab = scan == null && _authTab == 'scan' ? 'code' : _authTab;

    return CredScroll(
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12 * k,
          children: [
            if (!fixedServer) _modeSelector(c, k),
            _Lead(leadText),
            SettingsSeg<String>(
              label: '验证方式',
              value: effectiveTab,
              stretch: true,
              options: [const ('token', '访问令牌'), const ('code', '8 位配对码'), if (scan != null) const ('scan', '扫码连接')],
              onChanged: _busy
                  ? null
                  : (next) {
                      setState(() {
                        _authTab = next;
                        _error = null;
                      });
                      if (next == 'scan' && scan != null) {
                        unawaited(_scan(scan));
                      }
                    },
            ),
            if (!fixedServer)
              _FocusableUrlField(
                controller: _url,
                focusNode: _urlFocus,
                headerTrailing: canUseTailscale
                    ? TailscaleTriggerLink(controller: _tailscale, api: _api, disabled: _busy)
                    : null,
                bottomPanel: canUseTailscale
                    ? TailscalePeerPanel(
                        controller: _tailscale,
                        api: _api,
                        urlController: _url,
                        disabled: _busy,
                        onPickUrl: (pickedUrl) {
                          setState(() {
                            _url.text = pickedUrl;
                            _error = null;
                          });
                        },
                      )
                    : null,
                onSubmitted: (_) => _submit(),
              ),
            if (effectiveTab == 'scan' && scan != null)
              Container(
                padding: EdgeInsets.all(14 * k),
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: 10 * k,
                  children: [
                    TapIconView(TapIcon.qrCode, size: 24 * k, color: c.brand),
                    Text(
                      '扫描目标服务器「设备与访问令牌」或「局域网访问」中的配对二维码，识别后将立即发起连接。',
                      textAlign: TextAlign.center,
                      style: TapText.sans(11.6071, height: 17.5, color: c.fg2),
                    ),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 8 * k,
                      runSpacing: 8 * k,
                      children: [
                        TapButton(
                          label: '扫描二维码',
                          icon: TapIcon.camera,
                          primary: true,
                          onPressed: _busy ? null : () => _scan(scan),
                        ),
                        TapButton(
                          label: '手动输入配对码',
                          icon: TapIcon.keyboard,
                          onPressed: _busy
                              ? null
                              : () {
                                  setState(() {
                                    _authTab = 'code';
                                    _error = null;
                                  });
                                  WidgetsBinding.instance.addPostFrameCallback((_) {
                                    if (mounted) _codeFocus.requestFocus();
                                  });
                                },
                        ),
                      ],
                    ),
                  ],
                ),
              )
            else if (effectiveTab == 'code') ...[
              if (hasScannedLong)
                ScannedPairingCard(
                  onClearToManual: () {
                    setState(() {
                      _scannedLongCode = null;
                      _error = null;
                    });
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) _codeFocus.requestFocus();
                    });
                  },
                ),
              PairingCodeBoxes(
                label: '配对码',
                controller: _code,
                focusNode: _codeFocus,
                enabled: !_busy,
                hintRight: hasScannedLong ? '也可输入 8 位配对码覆盖' : '不区分大小写 · 支持粘贴',
                onChanged: (val) {
                  if (_scannedLongCode != null && val.trim().isNotEmpty) {
                    setState(() => _scannedLongCode = null);
                  }
                },
                onSubmitted: (_) => _submit(),
              ),
              const _Lead('在目标服务器已登录的设备上打开「设置 → 访问与连接 → 设备与访问令牌」或「局域网访问」，输入二维码旁的 8 位配对码。'),
            ] else
              _RevealableTokenField(controller: _token, onSubmitted: (_) => _submit()),
            if (_error != null) FormError(_error!),
            if (effectiveTab != 'scan')
              InlineActions(
                children: [
                  TapButton(
                    label: _busy ? '正在连接…' : (_byCode && _directMode ? '配对' : '连接'),
                    primary: true,
                    busy: _busy,
                    onPressed: ready ? _submit : null,
                  ),
                  if (scan != null)
                    TapButton(label: '扫描二维码', icon: TapIcon.camera, onPressed: _busy ? null : () => _scan(scan)),
                ],
              ),
          ],
        ),
      ],
    );
  }
}

/// 圖示選擇器（IconPicker）。
class IconPicker extends StatelessWidget {
  const IconPicker({
    super.key,
    required this.value,
    required this.custom,
    required this.busy,
    required this.onPick,
    required this.onReset,
  });

  final String value;
  final bool custom;
  final bool busy;
  final ValueChanged<String> onPick;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6 * k,
      children: [
        Text(
          '图示',
          style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
        ),
        Wrap(
          spacing: 6 * k,
          runSpacing: 6 * k,
          children: [
            for (final item in serverIcons)
              FocusTap(
                onTap: busy
                    ? null
                    : () {
                        if (value != item.id) onPick(item.id);
                      },
                radius: TapSizes.radiusSm * k,
                unit: k,
                child: Semantics(
                  container: true,
                  inMutuallyExclusiveGroup: true,
                  checked: value == item.id,
                  button: true,
                  enabled: !busy,
                  label: item.label,
                  excludeSemantics: true,
                  onTap: busy || value == item.id ? null : () => onPick(item.id),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: busy || value == item.id ? null : () => onPick(item.id),
                    child: Opacity(
                      opacity: busy ? 0.5 : 1,
                      child: Container(
                        width: 40 * k,
                        height: 40 * k,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: value == item.id ? c.brandSoft : c.bg,
                          border: Border.all(
                            color: value == item.id ? mix(c.brand, 0.55, const Color(0x00000000)) : c.border,
                            width: k,
                          ),
                          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                        ),
                        child: TapIconView(item.icon, size: 18, color: value == item.id ? c.brand : c.fg2),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
        if (custom) TapTextButton(label: '恢复默认', onPressed: busy ? null : onReset),
      ],
    );
  }
}

/// 中轉伺服器詳情頁。
class _ServerSheet extends StatefulWidget {
  const _ServerSheet({required this.list, required this.id});

  final _ServerList list;
  final String id;

  @override
  State<_ServerSheet> createState() => _ServerSheetState();
}

class _ServerSheetState extends State<_ServerSheet> {
  String? _busy;
  final _errors = <String, String>{};

  ({BackendInfo info, int latency})? _live;
  String? _liveFor;

  SettingsController get _controller => SettingsScope.read(context);
  String get _at => '/servers/${Uri.encodeComponent(widget.id)}';

  @override
  void initState() {
    super.initState();
    widget.list.addListener(_changed);
    _detail();
  }

  @override
  void dispose() {
    widget.list.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    if (widget.list.list != null && widget.list.byId(widget.id) == null) {
      Navigator.of(context).maybePop();
      return;
    }
    setState(() {});
    _detail();
  }

  Future<void> _detail() async {
    final server = widget.list.byId(widget.id);
    if (server == null || server.state != 'online' || _liveFor == server.state) return;
    _liveFor = server.state;
    final watch = Stopwatch()..start();
    try {
      final json = await _controller.apiFor(widget.id).get<Map<String, dynamic>>('/info');
      if (mounted) setState(() => _live = (info: BackendInfo.fromJson(json), latency: watch.elapsedMilliseconds));
    } catch (_) {
      _liveFor = null;
    }
  }

  Future<void> _run(String kind, Future<void> Function() action) async {
    setState(() {
      _busy = kind;
      _errors.remove(kind);
    });
    try {
      await action();
      await widget.list.changed();
    } catch (failure) {
      if (mounted) setState(() => _errors[kind] = '$failure');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final server = widget.list.byId(widget.id);
    if (server == null) return const SizedBox.shrink();
    final api = _controller.localApi;
    final off = server.state == 'disconnected';
    final live = server.state == 'online' ? _live : null;
    final clis = live?.info.agents
        .where((agent) => agent.available && !isShell(agent.id))
        .map((agent) => agentLabel(agent.id, agent.name))
        .toList();
    final system = systemText(server.os, server.arch);
    final user = live?.info.user;
    final booted = live?.info.bootedAt;
    final now = DateTime.now().millisecondsSinceEpoch;
    return CredScroll(
      children: [
        CredFacts(
          rows: [
            ('网址', server.url),
            ('连接方式', '经当前主机中转'),
            ('状态', _stateText(server)),
            if (server.remoteName case final remote? when remote.isNotEmpty && remote != server.name) ('远端名称', remote),
            if (server.host case final host? when host.isNotEmpty) ('主机', host),
            ?(system == null ? null : ('系统', system)),
            ('版本', server.version != null && server.version!.isNotEmpty ? 'Tap-Code ${server.version}' : '未标版本号'),
            if (clis != null) ('CLI', clis.isNotEmpty ? clis.join('、') : '未找到'),
            if (user != null) ('执行身份', _Code(user.root ? 'root' : (user.name ?? '未知'))),
            if (booted != null) ('已运行', uptimeText(booted, now)),
            if (live != null) ('延迟', '${live.latency} 毫秒'),
            if (server.createdAt case final at?) ('添加于', dayText(at, now)),
          ],
        ),
        if (server.state == 'unauthorized')
          InlineActions(
            children: [
              TapButton(
                label: '重新连接',
                primary: true,
                onPressed: () => showSheet<void>(
                  context,
                  title: '重新连接「${server.name}」',
                  builder: (_) => SettingsScope(
                    controller: _controller,
                    child: _UnifiedAddServerSheet(list: widget.list, initialDirect: false, reconnectRelay: server),
                  ),
                ),
              ),
            ],
          )
        else ...[
          InlineActions(
            children: [
              TapButton(
                label: off ? '连接' : '断开连接',
                primary: off,
                busy: _busy == 'connection',
                onPressed: _busy == 'connection'
                    ? null
                    : () => _run('connection', () => api.put<Object?>('$_at/connection', {'connected': off})),
              ),
            ],
          ),
          _Lead(off ? '已断开连接：暂不在侧边栏显示该服务器的会话与提醒。点击「连接」即可恢复，无需重新配对。' : '断开后暂不显示该服务器的会话与提醒；远端正在运行的会话继续执行，可随时恢复连接。'),
          if (_errors['connection'] case final error?) FormError(error),
        ],
        RenameForm(
          label: '名称',
          value: server.name,
          limit: 40,
          busy: _busy == 'rename',
          onSave: (name) => _run('rename', () => api.patch<Object?>(_at, {'name': name})),
        ),
        if (_errors['rename'] case final error?) FormError(error),
        IconPicker(
          value: iconIdOf(icon: server.icon, remoteIcon: server.remoteIcon, os: server.os),
          custom: server.icon != null,
          busy: _busy == 'icon',
          onPick: (icon) => _run('icon', () => api.patch<Object?>(_at, {'icon': icon})),
          onReset: () => _run('icon', () => api.patch<Object?>(_at, {'icon': null})),
        ),
        if (_errors['icon'] case final error?) FormError(error),
        DangerAction(
          label: '移除这台服务器',
          confirm: '当前主机将断开并移除「${server.name}」，同时撤销其登录凭据。该服务器上的会话、文件与设置不受影响。',
          busy: _busy == 'remove',
          error: _errors['remove'],
          onConfirm: () => _run('remove', () => api.delete<Object?>(_at)),
        ),
      ],
    );
  }
}

class _Code extends StatelessWidget {
  const _Code(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Text(text, style: TapText.mono(11.6071, color: c.fg));
  }
}

/// 當前連接主工作區改名與圖示彈層（`/system/identity` 並同步至本地已保存清單）。
class _LocalSheet extends StatefulWidget {
  const _LocalSheet();

  @override
  State<_LocalSheet> createState() => _LocalSheetState();
}

class _LocalSheetState extends State<_LocalSheet> {
  var _busy = false;
  String? _error;

  Future<void> _save(Map<String, Object?> patch) async {
    final controller = SettingsScope.read(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final identity = await controller.localApi.put<Map<String, dynamic>>('/system/identity', patch);
      final info = controller.localInfo ?? const BackendInfo();
      final nextName = identity['name'] as String?;
      final nextIcon = identity['icon'] as String?;
      controller.setLocalInfo(info.withIdentity(name: nextName, icon: nextIcon));
      // 同步更新本地已保存的直連伺服器名稱與圖示，保持側邊欄切換選單一致。
      final activeId = controller.local.server.id;
      if (activeId.isNotEmpty) {
        final resolvedName = (nextName != null && nextName.trim().isNotEmpty)
            ? nextName.trim()
            : localName(name: null, host: info.host);
        await controller.servers.update(
          activeId,
          (current) => current.copyWith(name: resolvedName, icon: nextIcon, clearIcon: nextIcon == null),
        );
      }
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final info = controller.localInfo ?? const BackendInfo();
    final current = controller.local.server;
    final system = systemText(info.os, info.arch);
    final user = info.user;
    final name = info.name;
    return CredScroll(
      children: [
        CredFacts(
          rows: [
            if (current.displayAddress.isNotEmpty) ('网址', current.displayAddress),
            ('连接方式', _isLocalKernelServer(current) ? '本机内核' : '此设备直连'),
            if (info.host case final host? when host.isNotEmpty) ('主机', host),
            ?(system == null ? null : ('系统', system)),
            ('版本', info.version != null && info.version!.isNotEmpty ? 'Tap-Code ${info.version}' : '未标版本号'),
            if (user != null) ('执行身份', _Code(user.root ? 'root' : (user.name ?? '未知'))),
          ],
        ),
        const _Lead('侧边栏工作区名称将同步更新；其他服务器添加当前主机时，默认使用此处的名称与图示。'),
        RenameForm(
          label: '名称',
          value: _resolveActiveWorkspaceName(current, info),
          limit: 40,
          busy: _busy,
          onSave: (value) => _save({'name': value}),
        ),
        if (name != null && name.isNotEmpty)
          InlineActions(
            children: [
              TapTextButton(label: '恢复为主机名称', onPressed: _busy ? null : () => _save({'name': null})),
            ],
          ),
        IconPicker(
          value: _localIcon(info),
          custom: info.icon != null,
          busy: _busy,
          onPick: (icon) => _save({'icon': icon}),
          onReset: () => _save({'icon': null}),
        ),
        if (_error != null) FormError(_error!),
      ],
    );
  }
}

/// 已保存直連伺服器詳情頁。
class _DirectServerSheet extends StatefulWidget {
  const _DirectServerSheet({required this.id, required this.list});

  final String id;
  final _ServerList list;

  @override
  State<_DirectServerSheet> createState() => _DirectServerSheetState();
}

class _DirectServerSheetState extends State<_DirectServerSheet> {
  String? _error;
  var _busy = false;

  Future<void> _update(Server Function(Server) change) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await SettingsScope.read(context).servers.update(widget.id, change);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final server = controller.servers.list.where((server) => server.id == widget.id).firstOrNull;
    if (server == null) return const SizedBox.shrink();
    final isCurrent = server.id == controller.servers.active?.id;
    final isDenied = isCurrent && controller.local.link == Link.denied;
    final canSwitchToManual = server.manualRoute != null && server.activeRoute is! ManualServerRoute;
    final canReverifyNearby =
        server.needsReverify && server.activeRoute is NearbyServerRoute && nearbyConnectEntryVisible();
    return CredScroll(
      children: [
        CredFacts(
          rows: [
            ('网址', server.displayAddress),
            ('连接方式', _isLocalKernelServer(server) ? '本机内核' : '此设备直连'),
            (
              '状态',
              server.needsReverify
                  ? Server.reverifyMessage
                  : isCurrent && !isDenied
                  ? '当前连接'
                  : '已保存，尚未选择',
            ),
          ],
        ),
        _Lead(isCurrent ? '此处管理保存在当前设备的连接名称、图示与登录凭据。' : '此处管理保存在当前设备的登录凭据。确认切换后将断开当前工作区，再连接所选服务器。'),
        InlineActions(
          children: [
            if (!isCurrent && !canReverifyNearby)
              TapButton(
                label: '切换到此服务器',
                primary: true,
                onPressed: _busy
                    ? null
                    : () => showSheet<void>(
                        context,
                        title: '切换服务器',
                        builder: (_) => SettingsScope(
                          controller: controller,
                          child: _SwitchDirectSheet(id: server.id),
                        ),
                      ),
              ),
            if (canReverifyNearby)
              TapButton(
                label: '重新验证',
                primary: true,
                onPressed: () => showNearbyConnect(
                  context,
                  servers: controller.servers,
                  initialRemember: controller.servers.remembered(server.id),
                  onConnect: (_, _) {},
                  onConnectWithProof: (updated, remember, proof) {
                    unawaited(controller.servers.add(updated, remember: remember, proof: proof));
                  },
                ),
              ),
            if (canSwitchToManual)
              TapButton(
                label: '改用原网址',
                busy: _busy,
                onPressed: _busy
                    ? null
                    : () async {
                        setState(() {
                          _busy = true;
                          _error = null;
                        });
                        try {
                          await controller.servers.selectRoute(server.id, 'manual');
                        } catch (error) {
                          if (mounted) setState(() => _error = '$error');
                        } finally {
                          if (mounted) setState(() => _busy = false);
                        }
                      },
              ),
            TapButton(
              label: '重新登录',
              onPressed: () => showSheet<void>(
                context,
                title: '重新登录「${server.name}」',
                builder: (_) => SettingsScope(
                  controller: controller,
                  child: _UnifiedAddServerSheet(list: widget.list, initialDirect: true, reloginDirect: server),
                ),
              ),
            ),
          ],
        ),
        RenameForm(
          label: '名称',
          value: server.name,
          limit: 40,
          busy: _busy,
          onSave: (name) => _update((item) => item.copyWith(name: name)),
        ),
        const _Lead('仅更改当前设备上显示的名称与图示，不影响目标服务器与其他设备。'),
        IconPicker(
          value: iconIdOf(icon: server.icon),
          custom: server.icon != null,
          busy: _busy,
          onPick: (icon) => _update((item) => item.copyWith(icon: icon)),
          onReset: () => _update((item) => item.copyWith(clearIcon: true)),
        ),
        if (_error != null) FormError(_error!),
        DangerAction(
          label: '移除这台服务器',
          confirm: '当前设备将移除「${server.name}」的登录凭据，并在该服务器上撤销登录。该服务器上的会话、文件与设置不受影响。',
          busy: _busy,
          error: _error,
          onConfirm: () async {
            setState(() => _busy = true);
            try {
              await revokeDevice(server);
              await controller.servers.remove(widget.id);
              if (context.mounted) Navigator.of(context).pop();
            } catch (error) {
              if (mounted) {
                setState(() {
                  _error = '$error';
                  _busy = false;
                });
              }
            }
          },
        ),
      ],
    );
  }
}

/// 切換直連主工作區確認彈層。
class _SwitchDirectSheet extends StatefulWidget {
  const _SwitchDirectSheet({required this.id, this.onManage});

  final String id;
  final VoidCallback? onManage;

  @override
  State<_SwitchDirectSheet> createState() => _SwitchDirectSheetState();
}

class _SwitchDirectSheetState extends State<_SwitchDirectSheet> {
  var _busy = false;
  String? _error;

  Future<void> _confirmSwitch(Server target) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final controller = SettingsScope.read(context);
    FocusManager.instance.primaryFocus?.unfocus();
    controller.prefs.drafts.flush();
    try {
      await controller.workspace.switchTo(
        target.id,
        unmount: () async {
          if (controller.workspace.beforeRootChange != null) {
            await controller.workspace.beforeRootChange!();
          } else if (context.mounted) {
            Navigator.of(context).popUntil((route) => route.isFirst);
            await WidgetsBinding.instance.endOfFrame;
          }
        },
      );
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '切换失败：$error';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final target = controller.servers.list.where((item) => item.id == widget.id).firstOrNull;
    if (target == null) return const SizedBox.shrink();
    final current = controller.servers.active;
    return CredScroll(
      children: [
        Text(
          '切换到「${target.name}」？',
          style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: c.fg),
        ),
        CredFacts(
          rows: [
            if (target.displayAddress.isNotEmpty) ('网址', target.displayAddress),
            ('连接方式', _isLocalKernelServer(target) ? '本机内核' : '此设备直连'),
            ('状态', target.needsReverify ? Server.reverifyMessage : '已保存，尚未选择'),
          ],
        ),
        _Lead(current == null ? '当前设备将连接所选服务器。' : '当前设备将断开「${current.name}」及其中转连接。正在运行的任务继续执行，草稿与登录凭据保留。'),
        if (_error != null) FormError(_error!),
        Row(
          spacing: 8 * k,
          children: [
            if (widget.onManage != null) TapTextButton(label: '管理凭据', onPressed: _busy ? null : widget.onManage),
            const Spacer(),
            TapButton(label: '取消', onPressed: _busy ? null : () => Navigator.of(context).maybePop()),
            TapButton(
              label: _busy ? '正在切换…' : '确认切换',
              primary: true,
              busy: _busy,
              onPressed: _busy ? null : () => unawaited(_confirmSwitch(target)),
            ),
          ],
        ),
      ],
    );
  }
}
