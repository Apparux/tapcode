// 設定 →「插件」：插件市場（web/src/PluginMarket.tsx，樣式照 web/src/plugins.css）。先列出插件與狀態（未安装、已启用、
// 已停用），點一個打開它的頁面：安裝或卸載、啟用或停用（按了就做），底下是它自己的設定頁（在草稿裡改，按「保存」才
// 生效，見 plugin_pages.dart）。插件裝在伺服器的資料夾，手機與電腦共用；清單與開關存在伺服器上（lib/state/plugins.dart）。
// 內建插件以 Dart 重寫：App 照開關啟用、停用 Dart 版（lib/plugins/host.dart）；還沒有
// Dart 版的插件（自己做的）照樣列出、可以開關，插件頁寫明此應用尚不能執行。數字照網頁端手機版量的
// （app/tool/spec/measure.mjs 的 settings 情境，`SECTION=插件`、`CLICK=<插件名稱>`）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/plugins.dart';
import '../../plugins/host.dart' show dartPlugins;
import '../../state/plugins.dart';
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart' show DocScroll;
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx, TapSwitch;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/sheet.dart';
import 'parts.dart';
import 'plugin_pages.dart';
import 'settings.dart';

/// 清單（plugin.json）的 icon 是 Lucide 圖示的名稱；認不得的用拼圖（web/src/plugins/catalog.ts）。
TapIcon pluginIcon(String name) => switch (name) {
  'apple' => TapIcon.apple,
  'code-xml' => TapIcon.codeXml,
  'credit-card' => TapIcon.creditCard,
  'gauge' => TapIcon.gauge,
  'gem' => TapIcon.gem,
  'languages' => TapIcon.languages,
  'notebook-pen' => TapIcon.notebookPen,
  'shapes' => TapIcon.shapes,
  'workflow' => TapIcon.workflow,
  _ => TapIcon.puzzle,
};

/// 錯誤的字（照後端給的原因）。
String _reason(Object error) => error is ApiError ? error.message : '$error';

class PluginMarketPage extends StatefulWidget {
  const PluginMarketPage({super.key, this.initialPlugin});

  /// 從設定搜尋命中插件子項時直接開啟該插件詳情頁。
  final String? initialPlugin;

  @override
  State<PluginMarketPage> createState() => _PluginMarketPageState();
}

class _PluginMarketPageState extends State<PluginMarketPage> {
  late final PluginStore _store = pluginStoreOf(SettingsScope.read(context).localApi);
  String? _openedInitial;

  @override
  void initState() {
    super.initState();
    _store.addListener(_onStoreChanged);
    _store.refresh();
    _maybeOpenInitial();
  }

  @override
  void didUpdateWidget(covariant PluginMarketPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialPlugin != widget.initialPlugin) {
      _openedInitial = null;
      _maybeOpenInitial();
    }
  }

  @override
  void dispose() {
    _store.removeListener(_onStoreChanged);
    super.dispose();
  }

  void _onStoreChanged() => _maybeOpenInitial();

  void _maybeOpenInitial() {
    final target = widget.initialPlugin;
    if (target == null || target == _openedInitial) return;
    final list = _store.list;
    if (list == null || list.byId(target) == null) return;
    _openedInitial = target;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(openPlugin(context, _store, target));
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _store,
    builder: (context, _) {
      final list = _store.list;
      return SettingsSection(
        title: '插件市场',
        card: false,
        note: list == null ? null : '插件放在执行主机的 ${list.folder} 文件夹，每个插件一个文件夹；装没装、启用没与设置存在服务器上，手机和电脑共用',
        children: [
          if (list == null)
            _Loading(error: _store.error)
          else
            _PluginList(
              children: [
                for (final entry in list.plugins)
                  _PluginRow(
                    key: ValueKey(entry.manifest.id),
                    store: _store,
                    entry: entry,
                    onOpen: () => openPlugin(context, _store, entry.manifest.id),
                  ),
              ],
            ),
        ],
      );
    },
  );
}

/// 插件清單（`.plugin-list`）：沿用 [CardFrame] 卡片外框（`c.surface` 底、1px 邊框、圓角 12），列與列之間一條撐滿寬度的線。
class _PluginList extends StatelessWidget {
  const _PluginList({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return CardFrame(
      clip: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, child) in children.indexed)
            index == 0
                ? child
                // Container 照框線的寬度往內縮：跟 CSS 一樣，線佔 1 的高。
                : Container(
                    decoration: BoxDecoration(
                      border: Border(
                        top: BorderSide(color: c.border, width: k),
                      ),
                    ),
                    child: child,
                  ),
        ],
      ),
    );
  }
}

/// 讀取中（`.plugin-loading`）：轉圈與「正在读取插件…」；還沒讀到就失敗時寫原因。
class _Loading extends StatelessWidget {
  const _Loading({this.error});

  final String? error;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 18 * k, horizontal: setX * k),
      child: Row(
        spacing: 8 * k,
        children: [
          if (error == null) Spinner(size: 15 * k, color: c.mutedFg),
          Expanded(
            child: Text(
              error == null ? '正在读取插件…' : '读取失败：$error',
              style: TapText.sans(12.0714, height: 18.1, color: c.mutedFg),
            ),
          ),
        ],
      ),
    );
  }
}

/// 打開一個插件的頁面（手機推入一頁，電腦在右邊那一欄裡換）。
Future<void> openPlugin(BuildContext context, PluginStore store, String id) {
  final name = store.list?.byId(id)?.manifest.name ?? '插件';
  return openLevel(
    context,
    title: name,
    // 手機標題列的返回寫分類名稱「插件」；電腦右邊那一欄上面是照分類與層疊算出的路徑（‹ 插件 · 语言转换），不用這個字。
    back: '插件',
    builder: (context) {
      final page = PluginPage(store: store, id: id);
      return SplitLevels.of(context) == null ? SettingsScroll(child: page) : page;
    },
  );
}

/// 自己做的插件在沙箱裡執行，只能用宣告的權限：安裝前列出來讓你同意。預設插件是 Tap-Code 帶的，不必再問。
Future<bool> _consented(BuildContext context, PluginEntry entry) async {
  if (entry.group != 'custom') return true;
  final result = await showSheet<bool>(
    context,
    title: '安装插件',
    builder: (context) {
      final c = TapTheme.colorsOf(context);
      final k = cssPx(context);
      return DocScroll(
        top: 14,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 16 * k,
            children: [
              Text(installConsent(entry.manifest), style: TapText.sans(12.5357, height: 19.5, color: c.fg2)),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: 8 * k,
                children: [
                  TapButton(label: '取消', onPressed: () => Navigator.of(context).pop(false)),
                  TapButton(label: '安装', primary: true, onPressed: () => Navigator.of(context).pop(true)),
                ],
              ),
            ],
          ),
        ],
      );
    },
  );
  return result ?? false;
}

/// 插件的圖示方塊（`.plugin-icon`）：強調色 12% 的底、強調色的圖示；[large] 是插件頁頂端那一個。
class _PluginIcon extends StatelessWidget {
  const _PluginIcon({required this.icon, this.large = false});

  final String icon;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final side = (large ? 48 : 36) * 13 / 14;
    return Container(
      width: side,
      height: side,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: mix(c.brand, 0.12, const Color(0x00000000)),
        borderRadius: BorderRadius.circular(large ? TapSizes.radiusLg * 13 / 12 * k : TapSizes.radiusMd * k),
      ),
      child: TapIconView(pluginIcon(icon), size: large ? 26 : 20, stroke: large ? 1.6 : 1.75, color: c.brand),
    );
  }
}

/// 名稱與版本（`strong` 加 `small`）：基線對齊、中間隔 8，放不下時換行。
class _NameLine extends StatelessWidget {
  const _NameLine({required this.manifest, this.badge});

  final PluginManifest manifest;
  final Widget? badge;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Wrap(
      spacing: 8 * k,
      runSpacing: 4 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          manifest.name,
          style: TapText.sans(13.4643, height: 20.1964, weight: FontWeight.w600, color: c.fg),
        ),
        if (manifest.version.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: Text(
              'v${manifest.version}',
              style: TapText.sans(
                10.6786,
                height: 16.0179,
                color: c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
        ?badge,
      ],
    );
  }
}

/// 狀態的小膠囊（`.plugin-status`）：已启用是強調色、已停用灰、未安装框線、无法运行警示色。
class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.entry});

  final PluginEntry entry;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final status = pluginStatus(entry);
    final (Color? fill, Color fg, bool framed) = switch (status) {
      PluginStatus.enabled => (mix(c.brand, 0.14, const Color(0x00000000)), c.brand, false),
      PluginStatus.disabled => (c.muted, c.mutedFg, false),
      PluginStatus.available => (null, c.mutedFg, true),
      PluginStatus.unsupported => (mix(c.warning, 0.16, const Color(0x00000000)), mix(c.warning, 0.7, c.fg), false),
    };
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 2 * k),
      decoration: BoxDecoration(
        color: fill,
        border: framed ? Border.all(color: c.border, width: k) : null,
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Text(
        pluginStatusLabel[status]!,
        style: TapText.sans(10.6786, height: 16.0179, weight: FontWeight.w500, color: fg),
      ),
    );
  }
}

/// 插件清單的一列（`.plugin-row`）：點左邊打開插件頁；右邊直接切換——裝好的是啟用開關，沒裝的是「安装」，不能執行的
/// 只標狀態。
class _PluginRow extends StatefulWidget {
  const _PluginRow({super.key, required this.store, required this.entry, required this.onOpen});

  final PluginStore store;
  final PluginEntry entry;
  final VoidCallback onOpen;

  @override
  State<_PluginRow> createState() => _PluginRowState();
}

class _PluginRowState extends State<_PluginRow> {
  var _busy = false;
  String? _error;

  Future<void> _run(Future<void> Function() request) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await request();
    } catch (error) {
      if (mounted) setState(() => _error = _reason(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final entry = widget.entry;
    final manifest = entry.manifest;
    final on = entry.installed && entry.enabled && entry.supported;
    Widget control;
    if (entry.installed && entry.supported) {
      control = FocusTap(
        onTap: _busy ? null : () => _run(() => widget.store.setEnabled(manifest.id, !entry.enabled)),
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          toggled: on,
          label: '${on ? '停用' : '启用'}${manifest.name}',
          excludeSemantics: true,
          onTap: _busy ? null : () => _run(() => widget.store.setEnabled(manifest.id, !entry.enabled)),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _busy ? null : () => _run(() => widget.store.setEnabled(manifest.id, !entry.enabled)),
            child: SizedBox(
              width: 44,
              height: 44,
              child: Center(
                child: _busy ? Spinner(size: 16 * k, color: c.mutedFg) : TapSwitch(on: on),
              ),
            ),
          ),
        ),
      );
    } else if (!entry.installed && entry.supported) {
      control = TapButton(
        label: '安装',
        icon: TapIcon.download,
        iconSize: 14 * k,
        small: true,
        primary: true,
        busy: _busy,
        onPressed: _busy
            ? null
            : () async {
                if (await _consented(context, entry)) await _run(() => widget.store.install(manifest.id));
              },
      );
    } else {
      control = _StatusBadge(entry: entry);
    }
    return Padding(
      padding: EdgeInsets.only(right: setX * k),
      child: Row(
        spacing: 4 * k,
        children: [
          Expanded(
            child: Semantics(
              container: true,
              button: true,
              label: manifest.name,
              value: pluginRowText(entry, error: _error),
              excludeSemantics: true,
              onTap: widget.onOpen,
              child: DocPressable(
                onTap: widget.onOpen,
                child: Container(
                  constraints: BoxConstraints(minHeight: 64 * 13 / 14),
                  padding: EdgeInsets.fromLTRB(setX * k, 10 * k, 8 * k, 10 * k),
                  child: Row(
                    spacing: 12 * k,
                    children: [
                      _PluginIcon(icon: manifest.icon),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 2 * k,
                          children: [
                            _NameLine(manifest: manifest),
                            Text(
                              pluginRowText(entry, error: _error),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(11.6071, height: 16.8304, color: c.mutedFg),
                            ),
                          ],
                        ),
                      ),
                      TapIconView(TapIcon.chevronRight, size: 16, color: c.mutedFg),
                    ],
                  ),
                ),
              ),
            ),
          ),
          control,
        ],
      ),
    );
  }
}

/// 一個插件的頁面（PluginMarket.tsx 的 PluginPage）。
class PluginPage extends StatefulWidget {
  const PluginPage({super.key, required this.store, required this.id});

  final PluginStore store;
  final String id;

  @override
  State<PluginPage> createState() => _PluginPageState();
}

class _PluginPageState extends State<PluginPage> {
  String? _busy;
  String? _error;
  var _confirming = false;

  Future<void> _run(String action, Future<void> Function() request) async {
    setState(() {
      _busy = action;
      _error = null;
    });
    try {
      await request();
      if (mounted) setState(() => _confirming = false);
    } catch (error) {
      if (mounted) setState(() => _error = _reason(error));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.store, SettingsScope.of(context)]),
    builder: (context, _) {
      final list = widget.store.list;
      final entry = list?.byId(widget.id);
      if (list == null || entry == null) return const SettingsLoading();
      return _page(context, list, entry);
    },
  );

  Widget _page(BuildContext context, PluginList list, PluginEntry entry) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final controller = SettingsScope.of(context);
    final manifest = entry.manifest;
    // 插件在執行時才有它的設定頁；停用時插件不執行，也就沒有。
    final page = entry.installed
        ? activePluginPages(controller).where((page) => page.plugin == manifest.id).firstOrNull
        : null;
    final paused =
        entry.installed && !entry.enabled && manifest.hasSettingsPage && pluginPageOffered(controller, manifest.id);
    final meta = pluginMeta(entry, summary: page?.summary(controller) ?? const []);
    final pad = EdgeInsets.symmetric(horizontal: (setX + 1) * k);
    final busy = _busy != null;
    final small = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);

    Widget problem(String text) => Padding(
      padding: EdgeInsets.fromLTRB((setX + 1) * k, 10 * k, (setX + 1) * k, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: TapIconView(TapIcon.circleAlert, size: 14, color: c.destructive),
          ),
          Expanded(
            child: Text(text, style: TapText.sans(11.6071, height: 17.4107, color: c.destructive)),
          ),
        ],
      ),
    );

    final actions = <Widget>[
      if (!entry.installed)
        if (entry.supported)
          TapButton(
            label: '安装',
            icon: TapIcon.download,
            iconSize: 15 * k,
            primary: true,
            busy: _busy == 'install',
            onPressed: busy
                ? null
                : () async {
                    if (await _consented(context, entry)) {
                      await _run('install', () => widget.store.install(manifest.id));
                    }
                  },
          )
        else
          const SizedBox.shrink()
      else ...[
        if (entry.supported)
          TapButton(
            label: entry.enabled ? '停用' : '启用',
            icon: entry.enabled ? TapIcon.powerOff : TapIcon.power,
            iconSize: 15 * k,
            primary: !entry.enabled,
            busy: _busy == 'toggle',
            onPressed: busy ? null : () => _run('toggle', () => widget.store.setEnabled(manifest.id, !entry.enabled)),
          ),
        if (_confirming)
          Wrap(
            spacing: 8 * k,
            runSpacing: 8 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('卸载后插件文件夹与设置都会保留，重新安装时还原', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
              ArmedDangerButton(
                label: '卸载',
                onPressed: busy ? null : () => _run('uninstall', () => widget.store.uninstall(manifest.id)),
              ),
              TapButton(label: '取消', onPressed: () => setState(() => _confirming = false)),
            ],
          )
        else
          TapButton(
            label: '卸载',
            icon: TapIcon.trash2,
            iconSize: 15 * k,
            onPressed: busy ? null : () => setState(() => _confirming = true),
          ),
      ],
    ];

    return DefaultTextStyle.merge(
      style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 圖示與名稱、狀態，底下作者、標籤與設定頁摘要的第一項（`.plugin-head`）。
          Padding(
            padding: pad,
            child: Row(
              spacing: 14 * k,
              children: [
                _PluginIcon(icon: manifest.icon, large: true),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _NameLine(
                        manifest: manifest,
                        badge: _StatusBadge(entry: entry),
                      ),
                      if (meta.isNotEmpty)
                        Padding(
                          padding: EdgeInsets.only(top: 4 * k),
                          child: Wrap(
                            spacing: 6 * k,
                            runSpacing: 4 * k,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              for (final (index, part) in meta.indexed) ...[
                                if (index > 0)
                                  Opacity(
                                    opacity: 0.55,
                                    child: Container(
                                      width: 3,
                                      height: 3,
                                      decoration: BoxDecoration(color: c.mutedFg, shape: BoxShape.circle),
                                    ),
                                  ),
                                Text(part, style: small),
                              ],
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (manifest.description.isNotEmpty)
            Padding(
              padding: pad.copyWith(top: 12 * k),
              child: Text(manifest.description, style: TapText.sans(12.0714, height: 19.9179, color: c.fg2)),
            ),
          if (entry.problem != null) problem(entry.problem!),
          // App 裡沒有 Dart 版的插件：開關存在伺服器上，對網頁端生效，這裡不執行。
          if (entry.installed && !dartPlugins.contains(manifest.id))
            Padding(
              padding: EdgeInsets.fromLTRB((setX + 1) * k, 10 * k, (setX + 1) * k, 0),
              child: _Paused('此客户端尚不能运行这个插件；启用、停用与设置保存在服务器上，在网页端生效'),
            ),
          Padding(
            padding: pad.copyWith(top: 14 * k),
            child: Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: actions,
            ),
          ),
          if (_error != null) problem(_error!),
          // 插件文件夾（`.plugin-folder`）。
          Padding(
            padding: pad.copyWith(top: 12 * k),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6 * k,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 2 * k),
                  child: TapIconView(TapIcon.folderOpen, size: 13, color: c.mutedFg),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        const TextSpan(text: '插件文件夹 '),
                        TextSpan(
                          text: '${list.folder}/${entry.group}/${manifest.id}',
                          style: TapText.mono(10.6786, height: 16.7143, color: c.mutedFg),
                        ),
                      ],
                    ),
                    style: small,
                  ),
                ),
              ],
            ),
          ),
          if (page != null || paused)
            Container(
              margin: EdgeInsets.only(top: 22 * k),
              padding: EdgeInsets.only(top: 18 * k),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Semantics(
                container: true,
                explicitChildNodes: true,
                child: page != null
                    ? Builder(builder: page.builder)
                    : Padding(
                        padding: EdgeInsets.only(bottom: 14 * k),
                        child: const _Paused('插件已停用：启用后才能在这里改它的设置'),
                      ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 灰底的一句說明（`.plugin-paused`）。
class _Paused extends StatelessWidget {
  const _Paused(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
      child: Text(text, style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
    );
  }
}
