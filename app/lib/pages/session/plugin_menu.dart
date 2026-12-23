// 狀態列「更多」裡的「插件」那一層與電腦版狀態列插件按鈕的小框（網頁端 web/src/plugins/PluginsMenu.tsx 的 PluginList、
// usePluginSummary、PluginsMenu，樣式照 plugins.css 的 .plugin-menu-head、.plugin-menu-item、.plugin-menu-foot）：裝好的插件
// 一個一列，每個可以直接啟用或停用（伺服器上的狀態，手機與電腦共用），最下面「管理插件」打開設定裡的插件市場。清單是本機的
// （lib/plugins/host.dart 的 PluginHost），跟網頁端一樣：連上的其他伺服器的會話也照本機的開關。數字照網頁端量的
// （app/tool/spec/measure.mjs 的 status-plugins 情境；電腦版是 desk 情境的 CLICK=插件：）。
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/plugins.dart';
import '../../plugins/composer_addons.dart';
import '../../state/plugins.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, mix;
import '../../ui/form.dart' show TapSwitch, cssPx;
import '../../ui/drop_menu.dart' show LevelHead;
import '../../ui/icon.dart';
import '../../ui/press_fill.dart';
import '../../ui/ui_scale.dart';
import '../settings/plugin_market.dart' show pluginIcon;

/// 裝好的插件有幾個、幾個在用（「更多」裡那一列與按鈕的名稱寫的，網頁端的 usePluginSummary）；`loaded` 是清單讀到了。
({bool loaded, int active})? pluginSummary(PluginStore? store) {
  if (store == null) return null;
  final installed = store.list?.plugins.where((entry) => entry.installed) ?? const <PluginEntry>[];
  return (loaded: store.list != null, active: installed.where((entry) => entry.enabled && entry.supported).length);
}

/// 「插件」那一層的內容：上面一行說明（[head]：手機「更多」裡是「手机与电脑共用」，電腦狀態列的插件小框是
/// 「插件 · 手机和电脑共用」），裝好的插件一個一列，最下面「管理插件」。[locked]（輸入在另一台）時淡掉、點不到（啟用、停用
/// 插件會影響正在用的那台）。固定的 CSS 像素在滑鼠操作時乘 desktopPx。
class PluginMenuList extends StatefulWidget {
  const PluginMenuList({
    super.key,
    required this.store,
    required this.onManage,
    this.locked = false,
    this.head = '手机与电脑共用',
    this.addons = const [],
    this.onBack,
  });

  final PluginStore store;

  /// 按了「管理插件」（收起小框、打開設定的「插件」）。
  final VoidCallback onManage;
  final bool locked;
  final String head;
  final List<ComposerAddon> addons;
  final VoidCallback? onBack;

  @override
  State<PluginMenuList> createState() => _PluginMenuListState();
}

class _PluginMenuListState extends State<PluginMenuList> {
  /// 正在切換的插件；切換失敗的原因。
  String? _busy;
  String? _error;
  String? _selected;

  ComposerAddon? _addon(PluginEntry entry) {
    for (final addon in widget.addons) {
      if (addon.menuPluginId == entry.manifest.id) return addon;
    }
    return null;
  }

  Future<void> _toggle(PluginEntry entry) async {
    setState(() {
      _busy = entry.manifest.id;
      _error = null;
    });
    try {
      await widget.store.setEnabled(entry.manifest.id, !entry.enabled);
    } catch (error) {
      if (mounted) setState(() => _error = error is ApiError ? error.message : '$error');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    return ListenableBuilder(
      listenable: Listenable.merge([widget.store, ...widget.addons]),
      builder: (context, _) {
        final installed = widget.store.list?.plugins.where((entry) => entry.installed).toList() ?? const [];
        for (final entry in installed) {
          final addon = _addon(entry);
          if (entry.manifest.id != _selected || addon == null) continue;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LevelHead(back: '插件', title: entry.manifest.name, onBack: () => setState(() => _selected = null)),
              _Item(
                entry: entry,
                busy: _busy == entry.manifest.id,
                onToggle: _busy != null || widget.locked || !entry.supported ? null : () => _toggle(entry),
              ),
              if (entry.enabled && entry.supported)
                IgnorePointer(
                  ignoring: widget.locked,
                  child: Opacity(opacity: widget.locked ? 0.45 : 1, child: addon.menu(context)),
                ),
              if (_error case final error?)
                Padding(
                  padding: EdgeInsets.all(8 * px),
                  child: Text(error, style: TapText.sans(11.6071, color: c.mutedFg)),
                ),
            ],
          );
        }
        final empty = TapText.sans(11.6071, height: 17.4107, color: c.mutedFg);
        final list = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (installed.isEmpty)
              Padding(
                padding: EdgeInsets.symmetric(horizontal: 8 * px, vertical: 10 * px),
                child: Text('还没有安装插件', style: empty),
              )
            else
              for (final entry in installed)
                _Item(
                  entry: entry,
                  busy: _busy == entry.manifest.id,
                  onToggle: _busy != null || widget.locked || !entry.supported ? null : () => _toggle(entry),
                  onOpen: _addon(entry) == null || widget.locked
                      ? null
                      : () => setState(() => _selected = entry.manifest.id),
                ),
            if (_error case final error?)
              Semantics(
                liveRegion: true,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8 * px, vertical: 10 * px),
                  child: Text(error, style: empty),
                ),
              ),
            Container(
              margin: EdgeInsets.only(top: 3 * px),
              padding: EdgeInsets.only(top: 3 * px),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border.withValues(alpha: 0.78), width: px),
                ),
              ),
              child: _Manage(onTap: widget.locked ? null : widget.onManage),
            ),
          ],
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.onBack case final onBack?) LevelHead(back: '更多', title: '插件', onBack: onBack),
            // `.plugin-menu-head`：11.5×縮放、粗 500、淡色，留白 6 8 4。
            Padding(
              padding: EdgeInsets.fromLTRB(8 * px, 6 * px, 8 * px, 4 * px),
              child: Text(
                widget.head,
                style: TapText.sans(10.6786, height: 16.0179, weight: FontWeight.w500, color: c.mutedFg),
              ),
            ),
            // 輸入在另一台：淡掉、點不到（`.is-locked`）。
            if (widget.locked) Opacity(opacity: 0.45, child: IgnorePointer(child: list)) else list,
          ],
        );
      },
    );
  }
}

/// 一個插件（`.plugin-menu-item`）：圖示（28×縮放、淡品牌底）、名稱與狀態上下兩行、右邊開關（切換中轉圈）。至少 44 高，
/// 留白 6 8，按著時淡灰底。
class _Item extends StatefulWidget {
  const _Item({required this.entry, required this.busy, required this.onToggle, this.onOpen});

  final PluginEntry entry;
  final bool busy;
  final VoidCallback? onToggle;
  final VoidCallback? onOpen;

  @override
  State<_Item> createState() => _ItemState();
}

class _ItemState extends State<_Item> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final entry = widget.entry;
    final on = entry.enabled && entry.supported;
    final status = widget.busy
        ? '正在切换…'
        : !entry.supported
        ? '无法运行'
        : on
        ? '已启用'
        : '已停用';
    final px = cssPx(context);
    final side = 24.0 * px;
    final onTap = widget.onOpen ?? widget.onToggle;
    return Semantics(
      container: true,
      toggled: widget.onOpen == null ? on : null,
      button: widget.onOpen != null,
      enabled: onTap != null,
      label: entry.manifest.name,
      value: status,
      excludeSemantics: true,
      onTap: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: onTap == null ? null : (_) => setState(() => _down = true),
        onTapCancel: () => setState(() => _down = false),
        onTapUp: (_) => setState(() => _down = false),
        onTap: onTap,
        excludeFromSemantics: true,
        child: Container(
          constraints: BoxConstraints(minHeight: (UiScale.touchOf(context) ? 38 : 36) * px),
          padding: EdgeInsets.symmetric(horizontal: 7 * px, vertical: 4.5 * px),
          decoration: BoxDecoration(
            color: _down ? c.muted : null,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.82 * px),
          ),
          child: Row(
            spacing: 8 * px,
            children: [
              Container(
                width: side,
                height: side,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: mix(c.brand, 0.12, const Color(0x00000000)),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.82 * px),
                ),
                child: TapIconView(pluginIcon(entry.manifest.icon), size: 13.5 * px, color: c.brand),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.manifest.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.8, height: 16.8, weight: FontWeight.w500, color: entry.supported ? c.fg : c.mutedFg),
                    ),
                    Text(status, style: TapText.sans(10.3, height: 14.8, color: c.mutedFg)),
                  ],
                ),
              ),
              if (widget.busy)
                Spinner(size: 14 * px, color: c.mutedFg)
              else if (widget.onOpen != null)
                TapIconView(TapIcon.chevronRight, size: 13.5 * px, color: c.mutedFg)
              else
                Transform.scale(
                  scale: 0.82,
                  alignment: Alignment.centerRight,
                  child: TapSwitch(on: on),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 「管理插件」（`.plugin-menu-foot .text-button`）：撐滿、38 高、左右留 8，設定的圖示加字靠左，品牌色；按著時品牌色薄染的底
/// （`.text-button:active`）。
class _Manage extends StatelessWidget {
  const _Manage({required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    return Semantics(
      container: true,
      button: true,
      enabled: onTap != null,
      label: '管理插件',
      excludeSemantics: true,
      onTap: onTap,
      child: PressFill(
        onTap: onTap,
        excludeFromSemantics: true,
        child: Container(
          height: (UiScale.touchOf(context) ? 32 : 30) * px,
          padding: EdgeInsets.symmetric(horizontal: 7 * px),
          child: Row(
            spacing: 6 * px,
            children: [
              TapIconView(TapIcon.settings2, size: 13.5 * px, color: c.brand),
              Text(
                '管理插件',
                style: TapText.sans(11.4, height: 16.8, weight: FontWeight.w500, color: c.brand),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
