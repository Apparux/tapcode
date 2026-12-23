// 狀態列右邊的「更多」（⋯）點開的小框：開發伺服器、專案動作、設備、插件一列一項寫著現在的；開發伺服器點了就打開預覽，
// 專案動作、設備、插件點進去是那一項的內容（左上返回，換層有過場）。輸入在另一台時預覽與插件點不到（會動到正在用的
// 那台），設備照樣能看。對應 web/src/StatusMore.tsx 的 MorePanel、web/src/ActionsChip.tsx 的 ActionsMenu（在
// actions_menu.dart）與 web/src/SessionDevices.tsx 的 DevicesPanel（statusPopover.css 的 .status-more-row、
// .session-devices-list）；數字照網頁端量的（app/tool/spec/measure.mjs 的 status-more、status-actions*、status-plugins、devices
// 情境）。內距、間隔、框線、圓角、圖示是寫死的 CSS 像素（電腦上乘 desktopPx），字級跟著介面大小。小框掛在狀態列裡：
// 沒寫字色的字（裝置名稱、切換確認的兩句）照狀態列的說明灰。
// 電腦上狀態列擠的時候，本机、設備、插件那幾顆收進這裡：一樣一列一項，點進去是原本那個小框的內容。
// 插件那一層在 plugin_menu.dart（本機的插件清單，可以直接開關，「管理插件」打開設定的插件市場）；預覽收起來時第一列換成
// 「返回预览」（回到預覽，頁面還在原處，dev_preview.dart）。
import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/widgets.dart';

import '../../api/stream.dart' show SessionDevice;
import '../../logic/devices.dart';
import '../../logic/machine.dart';
import '../../logic/project_actions.dart';
import '../../state/plugins.dart';
import '../../plugins/composer_addons.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../ui/controls.dart' show TapButton, mix;
import '../../ui/drop_menu.dart' show LevelHead;
import '../../ui/form.dart' show cssPx;
import '../../ui/git_notice.dart' show showGitNotice;
import '../../ui/icon.dart';
import '../../ui/level_motion.dart';
import '../../ui/status_popover.dart';
import '../../ui/ui_scale.dart';
import 'actions_menu.dart';
import 'machine_panel.dart';
import 'plugin_menu.dart';
import '../../ui/key_focus.dart';

/// 「项目动作」那一層要的（終端會話沒有）：會話所在的那台、會話、打開會話旁的終端、打開編輯頁。
typedef MoreActions = ({ServerSpace space, String session, VoidCallback onTerminal, VoidCallback onEdit});

/// 小框裡的哪一層。
enum _View { menu, devices, actions, plugins, machine }

class MorePanel extends StatefulWidget {
  const MorePanel({
    super.key,
    required this.devices,
    required this.self,
    required this.mine,
    this.reserved = false,
    required this.onSwitch,
    required this.onKick,
    required this.onClose,
    required this.onMissing,
    this.ports = const [],
    this.hidden,
    this.onReturn,
    this.locked = false,
    this.onPort,
    this.actions,
    this.plugins,
    this.addons = const [],
    this.onPlugins,
    this.onFiles,
    this.onDirectory,
    this.directory,
    this.machine,
  });

  final List<SessionDevice> devices;

  /// 這個頁面的連線 ID。
  final String? self;

  /// 這個頁面正在輸入。
  final bool mine;
  final bool reserved;

  /// 會話開著的開發伺服器（會話結束了就沒有）：一個連接埠一列「预览开发服务器」，點了交給 [onPort]。
  final List<int> ports;

  /// 預覽收起來了（頁面還在原處）：那個連接埠；這時只有一列「返回预览」，點了交給 [onReturn]（網頁端 StatusMore 的 dev.hidden）。
  final int? hidden;
  final VoidCallback? onReturn;

  /// 輸入在另一台：預覽與插件點不到，設備照樣能看。
  final bool locked;
  final ValueChanged<int>? onPort;

  /// 專案動作；終端會話沒有，是 null。
  final MoreActions? actions;

  /// 本機的插件清單（「插件」那一層）；沒有時不列這一列。
  final PluginStore? plugins;
  final List<ComposerAddon> addons;

  /// 「管理插件」：打開設定的「插件」（小框先收起）。
  final VoidCallback? onPlugins;
  final VoidCallback? onFiles;
  final VoidCallback? onDirectory;
  final String? directory;

  /// 狀態列擠的時候收進來的「本机」：名稱（其他伺服器寫那台的）、CPU 與記憶體、「各会话的占用」。
  final ({String label, MachineSummary machine, VoidCallback onDetail})? machine;
  final VoidCallback onSwitch;
  final ValueChanged<String> onKick;

  /// 收起小框（點了預覽、動作開了終端之後）。
  final VoidCallback onClose;
  final ValueChanged<String> onMissing;

  @override
  State<MorePanel> createState() => _MorePanelState();
}

class _MorePanelState extends State<MorePanel> {
  var _view = _View.menu;

  /// 專案的 tap-code.json（`GET /sessions/{id}/settings/actions` 的 content，網頁端 useProjectActions）：「项目动作」
  /// 那一列與那一層共用一份。
  ActionsFile _file = (loading: true, content: null);

  @override
  void initState() {
    super.initState();
    final actions = widget.actions;
    if (actions != null) {
      actions.space.api
          .get<Map<String, dynamic>>('/sessions/${Uri.encodeComponent(actions.session)}/settings/actions')
          .then(
            (json) {
              if (mounted) setState(() => _file = (loading: false, content: json['content'] as String? ?? ''));
            },
            // 讀不到時照網頁端當成還沒有動作。
            onError: (Object _) {
              if (mounted) setState(() => _file = (loading: false, content: null));
            },
          );
    }
  }

  void _back() => setState(() => _view = _View.menu);

  @override
  Widget build(BuildContext context) {
    final actions = widget.actions;
    final Widget content = switch (_view) {
      // 設備回到狀態列上（視窗變寬）時清單是空的：退回選單，不停在空的那一層。
      _View.devices when widget.devices.isNotEmpty => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LevelHead(back: '更多', title: '设备', onBack: _back),
          _DevicesPanel(
            devices: widget.devices,
            self: widget.self,
            mine: widget.mine,
            reserved: widget.reserved,
            onSwitch: widget.onSwitch,
            onKick: widget.onKick,
          ),
        ],
      ),
      _View.plugins when widget.plugins != null => PluginMenuList(
        store: widget.plugins!,
        addons: widget.addons,
        onBack: _back,
        locked: widget.locked,
        onManage: () {
          widget.onClose();
          final open = widget.onPlugins;
          open == null ? widget.onMissing('插件') : open();
        },
      ),
      _View.actions when actions != null => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LevelHead(back: '更多', title: '项目动作', onBack: _back),
          ActionsMenu(
            space: actions.space,
            session: actions.session,
            file: _file,
            onTerminal: actions.onTerminal,
            onEdit: actions.onEdit,
            onClose: widget.onClose,
          ),
        ],
      ),
      _View.machine when widget.machine != null => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LevelHead(back: '更多', title: widget.machine!.label, onBack: _back),
          MachinePanel(
            label: widget.machine!.label,
            machine: widget.machine!.machine,
            head: false,
            onDetail: () {
              widget.onClose();
              widget.machine!.onDetail();
            },
          ),
        ],
      ),
      _ => _menu(),
    };
    // 換層的過場（小框的高度平滑變化、內容滑入），見 ui/level_motion.dart。
    return LevelMotion(level: _view, depth: _view == _View.menu ? 0 : 1, child: content);
  }

  Widget _menu() {
    final summary = deviceSummary(widget.devices, widget.self);
    final file = _file;
    final onPort = widget.onPort;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 2 * cssPx(context),
      children: [
        if (widget.onDirectory case final open?)
          _MoreRow(
            icon: TapIcon.folderOpen,
            label: '更改工作目录',
            value: widget.directory ?? '',
            onTap: widget.locked
                ? null
                : () {
                    widget.onClose();
                    open();
                  },
          ),
        if (widget.onFiles case final open?)
          _MoreRow(
            icon: TapIcon.folderTree,
            label: '文件',
            value: '',
            onTap: () {
              widget.onClose();
              open();
            },
          ),
        if (widget.directory case final path? when path.isNotEmpty)
          _MoreRow(
            icon: TapIcon.copy,
            label: '复制路径',
            value: '',
            onTap: () async {
              await Clipboard.setData(ClipboardData(text: path));
              if (!mounted) return;
              showGitNotice(context, '已复制路径');
              widget.onClose();
            },
          ),
        if (widget.hidden case final hidden?)
          _MoreRow(
            icon: TapIcon.appWindow,
            brand: true,
            label: '返回预览',
            value: ':$hidden',
            onTap: widget.locked || widget.onReturn == null
                ? null
                : () {
                    widget.onClose();
                    widget.onReturn!();
                  },
          )
        else
          for (final port in widget.ports)
            _MoreRow(
              icon: TapIcon.appWindow,
              brand: true,
              label: '预览开发服务器',
              value: ':$port',
              onTap: widget.locked || onPort == null
                  ? null
                  : () {
                      widget.onClose();
                      onPort(port);
                    },
            ),
        if (widget.actions != null)
          _MoreRow(
            icon: TapIcon.play,
            label: '项目动作',
            // 還在讀時空著；讀不到時照網頁端當成還沒有動作。
            value: file.loading ? '' : actionsValue(file.content ?? ''),
            more: true,
            onTap: () => setState(() => _view = _View.actions),
          ),
        if (widget.devices.isNotEmpty)
          _MoreRow(
            icon: TapIcon.monitorSmartphone,
            label: '设备',
            value: '${summary.machines} 台${summary.typing.isNotEmpty ? ' · ${summary.typing}' : ''}',
            more: true,
            onTap: () => setState(() => _view = _View.devices),
          ),
        if (widget.plugins case final store?)
          ListenableBuilder(
            listenable: store,
            builder: (context, _) {
              final summary = pluginSummary(store)!;
              return _MoreRow(
                icon: TapIcon.puzzle,
                label: '插件',
                value: summary.loaded ? '${summary.active} 个启用中' : '',
                more: true,
                onTap: widget.locked ? null : () => setState(() => _view = _View.plugins),
              );
            },
          ),
        if (widget.machine case final machine?)
          _MoreRow(
            icon: TapIcon.cpu,
            label: machine.label,
            value: summaryText(machine.machine) ?? '',
            more: true,
            onTap: () => setState(() => _view = _View.machine),
          ),
      ],
    );
  }
}

/// 電腦版狀態列的「▷ 动作」點開的小框（ActionsChip.tsx 的 GitPopover 裡的 ActionsMenu）：讀這個專案的 tap-code.json，列出動作。
class ActionsPanel extends StatefulWidget {
  const ActionsPanel({super.key, required this.actions, required this.onClose});

  final MoreActions actions;
  final VoidCallback onClose;

  @override
  State<ActionsPanel> createState() => _ActionsPanelState();
}

class _ActionsPanelState extends State<ActionsPanel> {
  ActionsFile _file = (loading: true, content: null);

  @override
  void initState() {
    super.initState();
    final actions = widget.actions;
    actions.space.api
        .get<Map<String, dynamic>>('/sessions/${Uri.encodeComponent(actions.session)}/settings/actions')
        .then(
          (json) {
            if (mounted) setState(() => _file = (loading: false, content: json['content'] as String? ?? ''));
          },
          // 讀不到時照網頁端當成還沒有動作。
          onError: (Object _) {
            if (mounted) setState(() => _file = (loading: false, content: null));
          },
        );
  }

  @override
  Widget build(BuildContext context) => ActionsMenu(
    space: widget.actions.space,
    session: widget.actions.session,
    file: _file,
    onTerminal: widget.actions.onTerminal,
    onEdit: widget.actions.onEdit,
    onClose: widget.onClose,
  );
}

/// 電腦版狀態列的設備鈕點開的小框（SessionDevices.tsx 的 DevicesPanel）：連著這個會話的裝置，切到這台、斷開別台。
class DevicesPanel extends StatelessWidget {
  const DevicesPanel({
    super.key,
    required this.devices,
    required this.self,
    required this.mine,
    this.reserved = false,
    required this.onSwitch,
    required this.onKick,
  });

  final List<SessionDevice> devices;
  final String? self;
  final bool mine;
  final bool reserved;
  final VoidCallback onSwitch;
  final ValueChanged<String> onKick;

  @override
  Widget build(BuildContext context) =>
      _DevicesPanel(devices: devices, self: self, mine: mine, reserved: reserved, onSwitch: onSwitch, onKick: onKick);
}

/// 一列（`.status-more-row`）：圖示、名稱、右邊現在的值（`brand` 的圖示與值是品牌色）；點進去還有一層的寫箭頭；
/// [onTap] 是 null 時按不下（淡到 0.45）。
class _MoreRow extends StatefulWidget {
  const _MoreRow({
    required this.icon,
    required this.label,
    required this.value,
    required this.onTap,
    this.more = false,
    this.brand = false,
  });

  final TapIcon icon;
  final String label;
  final String value;
  final VoidCallback? onTap;
  final bool more;
  final bool brand;

  @override
  State<_MoreRow> createState() => _MoreRowState();
}

class _MoreRowState extends State<_MoreRow> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final enabled = widget.onTap != null;
    final accent = widget.brand ? c.brand : c.mutedFg;
    final k = cssPx(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * 0.82 * k,
      unit: k,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: '${widget.label} ${widget.value}'.trim(),
        excludeSemantics: true,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onTap,
            child: Opacity(
              opacity: enabled ? 1 : 0.45,
              child: Container(
                constraints: BoxConstraints(minHeight: (touch ? 34 : 30) * k),
                padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 4 * k),
                decoration: BoxDecoration(
                  color: _down && enabled
                      ? c.fg.withValues(alpha: 0.09)
                      : (!touch && _over && enabled ? c.muted : null),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.82 * k),
                ),
                child: Row(
                  spacing: 8 * k,
                  children: [
                    TapIconView(widget.icon, size: 14 * k, color: accent),
                    Text(widget.label, style: TapText.sans(11.8, height: 17.2, color: c.fg)),
                    Expanded(
                      child: Text(
                        widget.value,
                        textAlign: TextAlign.right,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(
                          11.0,
                          height: 16.0,
                          color: accent,
                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                    ),
                    if (widget.more) TapIconView(TapIcon.chevronRight, size: 13.5 * k, color: c.mutedFg),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 連著這個會話的裝置（`DevicesPanel`）：一列一台，正在輸入的那一台用品牌色標出來；其他頁面可以斷開（再按一次確認）；
/// 輸入在別台時底下可以切到這台。
class _DevicesPanel extends StatefulWidget {
  const _DevicesPanel({
    required this.devices,
    required this.self,
    required this.mine,
    required this.reserved,
    required this.onSwitch,
    required this.onKick,
  });

  final List<SessionDevice> devices;
  final String? self;
  final bool mine;
  final bool reserved;
  final VoidCallback onSwitch;
  final ValueChanged<String> onKick;

  @override
  State<_DevicesPanel> createState() => _DevicesPanelState();
}

class _DevicesPanelState extends State<_DevicesPanel> {
  /// 按了「断开」的那一列：再按一下「确认断开」才斷；4 秒沒按就收回去。
  String? _kicking;
  Timer? _timer;

  /// 按了「切换到这台输入」：先問一次（`.session-devices-confirm`），確認了才切。
  var _confirming = false;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _askKick(String id) {
    _timer?.cancel();
    setState(() => _kicking = id);
    _timer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _kicking = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final devices = widget.devices;
    final self = widget.self;
    final me = devices.where((item) => item.id == self).firstOrNull;
    final holder = devices.where((item) => item.controlling).firstOrNull;
    final note = widget.mine
        ? '此页面正在输入，其他设备仅可查看；如需在其他设备输入，请在该设备上切换。'
        : holder != null
        ? '${holder.name} 正在输入，此页面仅可查看。'
        : widget.reserved
        ? '控制权保留在另一台设备。'
        : '当前没有设备持有输入权。';
    final others = devices.any((item) => item.id != self);
    final small = TapText.sans(10.6786, height: 16, color: c.mutedFg);
    final em = TapText.sans(10.2143, height: 15, color: c.mutedFg);
    final k = cssPx(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const PopHead('连接此会话的设备'),
        Padding(
          padding: EdgeInsets.fromLTRB(2 * k, 2 * k, 2 * k, 4 * k),
          child: Column(
            spacing: 2 * k,
            children: [
              for (final item in sortedDevices(devices, self))
                () {
                  final agent = describeAgent(item.agent);
                  final icon = switch (agent.kind) {
                    'phone' => TapIcon.smartphone,
                    'tablet' => TapIcon.tablet,
                    _ => TapIcon.monitor,
                  };
                  final here = item.id == self;
                  final sibling = !here && me?.device == item.device;
                  return Container(
                    padding: EdgeInsets.fromLTRB(6 * k, 5.5 * k, (here ? 6 : 2) * k, 5.5 * k),
                    decoration: BoxDecoration(
                      color: item.controlling ? c.brand.withValues(alpha: 0.07) : null,
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    ),
                    child: Row(
                      spacing: 8 * k,
                      children: [
                        TapIconView(icon, size: 14.5 * k, color: item.controlling ? c.brand : c.mutedFg),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: k,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.baseline,
                                textBaseline: TextBaseline.alphabetic,
                                spacing: 5 * k,
                                children: [
                                  Flexible(
                                    child: Text(
                                      item.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TapText.sans(11.6, height: 16.8, weight: FontWeight.w600, color: c.fg),
                                    ),
                                  ),
                                  if (here) Text('这个页面', style: em),
                                  if (sibling) Text('同一台的另一个页面', style: em),
                                ],
                              ),
                              Text(
                                // 經中轉的寫在狀態後面（窄的畫面省略的是後面的裝置與客戶端）。
                                [
                                  item.active ? '正在看' : '在后台',
                                  if (item.via != null) '经 ${item.via} 中转',
                                  agent.device,
                                  item.client ?? agent.browser,
                                ].join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: small,
                              ),
                            ],
                          ),
                        ),
                        if (_kicking == item.id)
                          FocusTap(
                            onTap: () {
                              setState(() => _kicking = null);
                              widget.onKick(item.id);
                            },
                            radius: TapSizes.radiusSm * k,
                            unit: k,
                            child: Semantics(
                              button: true,
                              label: '确认断开',
                              excludeSemantics: true,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () {
                                  setState(() => _kicking = null);
                                  widget.onKick(item.id);
                                },
                                // `.session-device-kick.is-confirm`：28 高、左右 10、淡紅底、紅字。
                                child: Container(
                                  height: 28 * k,
                                  padding: EdgeInsets.symmetric(horizontal: 10 * k),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: mix(c.destructive, 0.10, c.bg, space: MixSpace.oklab),
                                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                                  ),
                                  child: Text(
                                    '确认断开',
                                    style: TapText.sans(
                                      11.1429,
                                      height: 16.7,
                                      weight: FontWeight.w500,
                                      color: c.destructive,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          )
                        else ...[
                          Container(
                            padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 2 * k),
                            decoration: BoxDecoration(
                              color: item.controlling ? mix(c.brand, 0.14, c.bg, space: MixSpace.oklab) : c.muted,
                              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 4 * k,
                              children: [
                                TapIconView(
                                  item.controlling ? TapIcon.keyboard : TapIcon.eye,
                                  size: 13 * k,
                                  color: item.controlling ? c.brand : c.mutedFg,
                                ),
                                Text(
                                  item.controlling ? '正在输入' : '仅可查看',
                                  style: TapText.sans(
                                    10.6786,
                                    height: 16,
                                    weight: item.controlling ? FontWeight.w500 : FontWeight.w400,
                                    color: item.controlling ? c.brand : c.mutedFg,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (!here)
                            FocusTap(
                              onTap: () => _askKick(item.id),
                              unit: k,
                              child: Semantics(
                                button: true,
                                label: '断开 ${item.name} 的这个页面',
                                excludeSemantics: true,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => _askKick(item.id),
                                  child: SizedBox(
                                    width: 28 * k,
                                    height: 28 * k,
                                    child: Center(
                                      child: TapIconView(TapIcon.unplug, size: 14 * k, color: c.mutedFg),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ],
                    ),
                  );
                }(),
            ],
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(8 * k, 2 * k, 8 * k, 8 * k),
          child: Text(
            '$note${others ? '不用的页面可以断开（插头图示），它要按「重新连接」才会回来。' : ''}',
            style: TapText.sans(11.1429, height: 16.7, color: c.mutedFg),
          ),
        ),
        if (!widget.mine && (holder != null || widget.reserved))
          if (_confirming)
            // `.status-pop-foot` 裡的 `.session-devices-confirm`：一句問句、一句後果（兩句隔 2），隔 8 是右下「取消」
            // 「确认切换」。上面隔 2、一條接縫，再留 4 + 6。
            Container(
              margin: EdgeInsets.only(top: 2 * k),
              padding: EdgeInsets.fromLTRB(8 * k, 10 * k, 8 * k, 4 * k),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: k),
                ),
              ),
              // 不給名稱：iOS 上有名稱的元素是一整塊，裡面的「取消」「确认切换」點不到（螢幕閱讀器、照名稱點的測試）。
              child: Semantics(
                container: true,
                explicitChildNodes: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 網頁端的 strong（700）沒寫字色：照狀態列的說明灰。
                    Text(
                      '切换到这台设备输入？',
                      style: TapText.sans(11.6071, height: 17.4, weight: FontWeight.w700, color: c.mutedFg),
                    ),
                    SizedBox(height: 2 * k),
                    Text(
                      holder == null ? '切换后，其他设备只能查看此会话。' : '${holder.name} 的输入卡会变灰，要输入得再切回去。',
                      style: TapText.sans(11.6071, height: 17.4, color: c.mutedFg),
                    ),
                    SizedBox(height: 8 * k),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      spacing: 8 * k,
                      children: [
                        TapButton(label: '取消', small: true, onPressed: () => setState(() => _confirming = false)),
                        TapButton(label: '确认切换', small: true, primary: true, onPressed: widget.onSwitch),
                      ],
                    ),
                  ],
                ),
              ),
            )
          else
            PopAction(
              icon: TapIcon.arrowRightLeft,
              label: '切换到这台输入',
              first: true,
              onTap: () => setState(() => _confirming = true),
            ),
      ],
    );
  }
}
