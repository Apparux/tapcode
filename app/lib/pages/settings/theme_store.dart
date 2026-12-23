// 設定的「主题商店」（服务器區）：管理安裝在伺服器上的主題包（安裝、啟用、卸載與詳情檢視），所有設備共用；
// 這台裝置選用哪個主題、哪一套深淺以及終端配色開關屬本機偏好，統一收斂於「本设备 → 外观」。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/settings_draft.dart' show DraftPref;
import '../../logic/settings_nav.dart' show SectionId;
import '../../logic/themes.dart';
import '../../platform/open_url.dart';
import '../../state/theme_styles.dart';
import '../../theme/builtin_themes.dart' show builtinClaudeEntry;
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/theme_swatch.dart';
import 'appearance_page.dart' show SectionOpener;
import 'parts.dart';
import 'settings.dart';

/// 錯誤的字（照後端給的原因）。
String _reason(Object error) => error is ApiError && error.message.isNotEmpty ? error.message : '$error';

/// 解析目前裝置實際選用的主題 ID（與外观頁一致）。
String _activeThemeId(SettingsController controller) {
  final installed = installedThemes(controller.themeList);
  final chosen = controller.value<String>(DraftPref.theme);
  final shownEntry = chosen == defaultTheme || isLegacyThemeMode(chosen) || isOfficial(chosen)
      ? null
      : installed.where((entry) => entry.id == chosen).firstOrNull;
  return shownEntry?.id ?? (isOfficial(chosen) ? officialTheme : defaultTheme);
}

class ThemeStorePage extends StatefulWidget {
  const ThemeStorePage({super.key});

  @override
  State<ThemeStorePage> createState() => _ThemeStorePageState();
}

class _ThemeStorePageState extends State<ThemeStorePage> {
  late final SettingsController _controller = SettingsScope.read(context);

  @override
  void initState() {
    super.initState();
    // 打開時照伺服器重讀（另一台裝置可能裝了、停了）；讀到之前照這台裝置上次記下的。
    unawaited(_controller.themes.refresh());
  }

  void _open(BuildContext context, ThemeEntry entry) => openLevel(
    context,
    title: entry.manifest?.name ?? entry.id,
    back: '主题商店',
    builder: (inner) {
      final page = ThemePage(id: entry.id);
      return SplitLevels.of(inner) == null ? SettingsScroll(child: page) : page;
    },
  );

  /// 「Claude」（官方預設）主題頁：深淺（預設跟隨系統）與終端配色（預設關閉）。
  void _openClaude(BuildContext context) => openLevel(
    context,
    title: 'Claude',
    back: '主题商店',
    builder: (inner) =>
        SplitLevels.of(inner) == null ? const SettingsScroll(child: ClaudeThemePage()) : const ClaudeThemePage(),
  );

  /// 「经典」（原有預設作為備選）主題頁：在這裡切深淺。
  void _openOfficial(BuildContext context) => openLevel(
    context,
    title: '经典',
    back: '主题商店',
    builder: (inner) =>
        SplitLevels.of(inner) == null ? const SettingsScroll(child: OfficialThemePage()) : const OfficialThemePage(),
  );

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final store = controller.themes;
    final list = controller.themeList;
    final themes = installableStoreThemes(list);
    final activeId = _activeThemeId(controller);
    Widget builtinControl(String id, String name) => activeId == id
        ? const _StatusPill(label: '当前使用', brand: true)
        : Semantics(
            container: true,
            button: true,
            label: '使用$name',
            excludeSemantics: true,
            onTap: () => controller.stage(DraftPref.theme, id),
            child: TapButton(label: '使用', small: true, onPressed: () => controller.stage(DraftPref.theme, id)),
          );
    return SettingsSections(
      children: [
        SettingsSection(
          title: '官方内置',
          icon: TapIcon.sparkles,
          card: false,
          note: '内置主题始终可用，不能卸载；点击「使用」立即在当前设备生效，深浅与终端配色可在「本设备 → 外观」中调整',
          children: [
            _ThemeList(
              children: [
                _ThemeRow(
                  preview: ThemeSwatch(colors: claudePreview['light']!, split: claudePreview['dark']),
                  name: 'Claude',
                  badges: const [
                    _OfficialBadge(label: '官方默认', brand: true),
                    _StatusPill(label: '内置'),
                  ],
                  detail: builtinClaudeEntry.manifest!.summary!,
                  control: builtinControl(defaultTheme, 'Claude'),
                  onOpen: () => _openClaude(context),
                ),
                _ThemeRow(
                  preview: ThemeSwatch(colors: officialPreview['light']!, split: officialPreview['dark']),
                  name: '经典',
                  badges: const [
                    _OfficialBadge(label: '官方备选'),
                    _StatusPill(label: '内置'),
                  ],
                  detail: '浅色为白底、中性灰与紫罗兰强调色，深色为深灰底；支持深浅两套配色',
                  control: builtinControl(officialTheme, '经典'),
                  onOpen: () => _openOfficial(context),
                ),
              ],
            ),
          ],
        ),
        SettingsSection(
          title: '可以安装的主题',
          icon: TapIcon.store,
          card: false,
          note: '主题安装在服务器上，所有设备共用；安装后可直接点击「使用」在当前设备即时生效',
          children: [
            if (list == null)
              _Loading(error: store.error)
            else if (themes.isEmpty)
              const _Loading(empty: true)
            else
              _ThemeList(
                children: [
                  for (final entry in themes)
                    _StoreRow(
                      key: ValueKey('${entry.group}:${entry.id}'),
                      entry: entry,
                      active: activeId == entry.id,
                      onUse: () => controller.stage(DraftPref.theme, entry.id),
                      onOpen: () => _open(context, entry),
                    ),
                ],
              ),
            if (list != null && list.path.isNotEmpty) _Folder(folder: list.folder),
          ],
        ),
      ],
    );
  }
}

/// 安裝、卸載、啟用（送到本機後端，換上傳回的整份清單）。
Future<void> _request(SettingsController controller, String action, String id) => switch (action) {
  'install' => controller.themes.install(id),
  'uninstall' => controller.themes.uninstall(id),
  _ => controller.themes.setEnabled(id, true),
};

/// 清單（`.theme-list`）：沿用 [CardFrame] 卡片外框，列與列之間一條撐滿寬度的線（`li + li` 的上框）。
class _ThemeList extends StatelessWidget {
  const _ThemeList({required this.children});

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

/// 清單的一列（`.theme-row`）：左邊可以點的一塊（預覽、名稱與一句話說明、箭頭；上下 10、左 14、右 8，至少 68×縮放高，
/// 按著時淡灰底），右邊是安裝、啟用或狀態，離右緣 14、隔 8。沒有 [onOpen] 時左邊只是寫著（沒有箭頭）。
class _ThemeRow extends StatelessWidget {
  const _ThemeRow({
    required this.preview,
    required this.name,
    required this.detail,
    required this.control,
    this.version,
    this.badges = const [],
    this.onOpen,
  });

  final Widget preview;
  final String name;
  final String? version;
  final List<Widget> badges;
  final String detail;
  final Widget control;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final text = Container(
      constraints: const BoxConstraints(minHeight: 68 * 13 / 14),
      padding: EdgeInsets.fromLTRB(setX * k, 10 * k, 8 * k, 10 * k),
      child: Row(
        spacing: 12 * k,
        children: [
          preview,
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2 * k,
              children: [
                _NameLine(name: name, version: version, badges: badges),
                Text(
                  detail,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                ),
              ],
            ),
          ),
          if (onOpen != null) TapIconView(TapIcon.chevronRight, size: 16 * k, color: c.mutedFg),
        ],
      ),
    );
    return Padding(
      padding: EdgeInsets.only(right: setX * k),
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            child: onOpen == null
                ? Semantics(container: true, label: '$name，$detail', excludeSemantics: true, child: text)
                : Semantics(
                    container: true,
                    button: true,
                    label: name,
                    value: detail,
                    excludeSemantics: true,
                    onTap: onOpen,
                    child: DocPressable(onTap: onOpen, child: text),
                  ),
          ),
          control,
        ],
      ),
    );
  }
}

/// 名稱與版本（`strong` 加 `small`）：基線對齊、中間隔 8，放不下時換行；「默认」後面是「官方默认」的小標籤。
class _NameLine extends StatelessWidget {
  const _NameLine({required this.name, this.version, this.badge, this.badges = const [], this.large = false});

  final String name;
  final String? version;
  final Widget? badge;
  final List<Widget> badges;

  /// 主題頁的標題（`.theme-page-head h3`：17×縮放、650；版本 12×縮放）。
  final bool large;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final version = this.version;
    return Wrap(
      spacing: 8 * k,
      runSpacing: 4 * k,
      crossAxisAlignment: WrapCrossAlignment.end,
      children: [
        Text(
          name,
          style: large
              ? TapText.sans(15.7857, height: 23.6786, weight: FontWeight.w600, color: c.fg)
              : TapText.sans(13.4643, height: 20.1964, weight: FontWeight.w600, color: c.fg),
        ),
        if (version != null && version.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(bottom: (large ? 2 : 1.5) * k),
            child: Text(
              'v$version',
              style: large
                  ? TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)
                  : TapText.sans(
                      10.6786,
                      height: 16.0179,
                      color: c.mutedFg,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
        ?badge,
        ...badges,
      ],
    );
  }
}

/// 「官方默认／官方备选」微膠囊標籤。
class _OfficialBadge extends StatelessWidget {
  const _OfficialBadge({this.label = '官方默认', this.brand = false});

  final String label;
  final bool brand;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final bg = brand ? mix(c.brand, dark ? 0.18 : 0.11, c.surface, space: MixSpace.oklab) : c.muted;
    final fg = brand ? mix(c.brand, dark ? 0.85 : 0.82, c.fg, space: MixSpace.oklab) : c.fg2;
    return Padding(
      padding: EdgeInsets.only(bottom: 2 * k),
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 1 * k),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
        child: Text(
          label,
          style: TapText.sans(10.2143, height: 15.0, weight: FontWeight.w500, color: fg),
        ),
      ),
    );
  }
}

/// 已安裝、內置或當前使用主題的安靜狀態膠囊（[brand] 為 true 時以暖色品牌底強調「当前使用」）。
class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.label, this.brand = false});

  final String label;
  final bool brand;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final bg = brand ? mix(c.brand, dark ? 0.18 : 0.11, c.surface, space: MixSpace.oklab) : c.muted;
    final fg = brand ? mix(c.brand, dark ? 0.85 : 0.82, c.fg, space: MixSpace.oklab) : c.fg2;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 2 * k),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: Text(
        label,
        style: TapText.sans(10.6786, height: 16.0179, weight: FontWeight.w500, color: fg),
      ),
    );
  }
}

/// 不能用的主題（`.plugin-status.is-unsupported`）：警示色的小膠囊「无法使用」。
class _Unusable extends StatelessWidget {
  const _Unusable();

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 2 * k),
      decoration: BoxDecoration(
        color: mix(c.warning, 0.16, const Color(0x00000000)),
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Text(
        '无法使用',
        style: TapText.sans(10.6786, height: 16.0179, weight: FontWeight.w500, color: mix(c.warning, 0.7, c.fg)),
      ),
    );
  }
}

/// 可以安裝的主題的一列（StoreRow）：沒裝的直接「安装」，停用的「启用」，有問題的「无法使用」，已裝好可用的標「当前使用」
/// 或提供原地「使用」按鈕即時生效。
class _StoreRow extends StatefulWidget {
  const _StoreRow({super.key, required this.entry, required this.active, required this.onUse, required this.onOpen});

  final ThemeEntry entry;
  final bool active;
  final VoidCallback onUse;
  final VoidCallback onOpen;

  @override
  State<_StoreRow> createState() => _StoreRowState();
}

class _StoreRowState extends State<_StoreRow> {
  String? _busy;
  String? _error;

  Future<void> _run(String action) async {
    final controller = SettingsScope.read(context);
    setState(() {
      _busy = action;
      _error = null;
    });
    try {
      await _request(controller, action, widget.entry.id);
    } catch (error) {
      if (mounted) setState(() => _error = _reason(error));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final entry = widget.entry;
    final manifest = entry.manifest!;
    final busy = _busy != null;
    final Widget control;
    if (usableTheme(entry)) {
      control = widget.active
          ? const _StatusPill(label: '当前使用', brand: true)
          : Semantics(
              container: true,
              button: true,
              label: '使用${manifest.name}',
              excludeSemantics: true,
              onTap: widget.onUse,
              child: TapButton(label: '使用', small: true, onPressed: widget.onUse),
            );
    } else if (!entry.installed && entry.problems.isEmpty) {
      // 名稱帶上主題（網頁端的 aria-label「安装Claude」）：一列一顆，照名稱找得到是哪一個。
      control = Semantics(
        container: true,
        button: true,
        enabled: !busy,
        label: '安装${manifest.name}',
        excludeSemantics: true,
        onTap: busy ? null : () => unawaited(_run('install')),
        child: TapButton(
          label: '安装',
          icon: TapIcon.download,
          iconSize: 14 * k,
          small: true,
          primary: true,
          busy: busy,
          onPressed: busy ? null : () => unawaited(_run('install')),
        ),
      );
    } else if (entry.installed && !entry.enabled && entry.problems.isEmpty) {
      control = Semantics(
        container: true,
        child: TapButton(
          label: '启用',
          small: true,
          busy: busy,
          onPressed: busy ? null : () => unawaited(_run('enable')),
        ),
      );
    } else {
      control = const _Unusable();
    }
    final preview = previewProps(entry, defaultVariant(entry));
    return _ThemeRow(
      preview: ThemeSwatch(colors: preview.colors, split: preview.split),
      name: manifest.name,
      version: manifest.version,
      detail: _error ?? themeDetail(entry),
      control: control,
      onOpen: widget.onOpen,
    );
  }
}

/// 讀取中、還沒有可以安裝的主題、讀不到（`.plugin-loading`：上下 18、左右 14，13×縮放的淡色字）。
class _Loading extends StatelessWidget {
  const _Loading({this.error, this.empty = false});

  final String? error;
  final bool empty;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final loading = error == null && !empty;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 18 * k, horizontal: setX * k),
      child: Row(
        spacing: 8 * k,
        children: [
          if (loading) Spinner(size: 15 * k, color: c.mutedFg),
          Expanded(
            child: Text(
              empty
                  ? '尚无可以安装的主题'
                  : error != null
                  ? '读取失败：$error'
                  : '正在读取主题…',
              style: TapText.sans(12.0714, height: 18.1, color: c.mutedFg),
            ),
          ),
        ],
      ),
    );
  }
}

/// 自己做的主題放在哪裡（`.plugin-folder`）：資料夾圖示、說明與等寬的路徑。
class _Folder extends StatelessWidget {
  const _Folder({required this.folder});

  final String folder;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final small = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    return Padding(
      padding: EdgeInsets.fromLTRB((setX + 1) * k, 12 * k, (setX + 1) * k, 0),
      child: Row(
        spacing: 6 * k,
        children: [
          TapIconView(TapIcon.folderOpen, size: 13 * k, color: c.mutedFg),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  const TextSpan(text: '自定义主题放入 '),
                  TextSpan(
                    text: '$folder/custom',
                    style: TapText.mono(10.6786, height: 16.7143, color: c.mutedFg),
                  ),
                  const TextSpan(text: '，无需重新部署'),
                ],
              ),
              style: small,
            ),
          ),
        ],
      ),
    );
  }
}

/// 一個主題的頁面（ThemeStore.tsx 的 ThemePage）：大預覽、名稱與版本、作者與標籤、深淺與終端配色的切換、說明、出處、問題，
/// 安裝、使用、啟用、卸載。清單是設定共用的那一份（安裝、卸載之後商店那一頁跟著變）。
class ThemePage extends StatefulWidget {
  const ThemePage({super.key, required this.id});

  final String id;

  @override
  State<ThemePage> createState() => _ThemePageState();
}

class _ThemePageState extends State<ThemePage> {
  String? _busy;
  String? _error;
  var _confirming = false;

  // 主題的樣式檔讀到了（App 還沒套用的掛勾照它列）：重畫說明。
  void _styles() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    ThemeStyles.shared.addListener(_styles);
  }

  @override
  void dispose() {
    ThemeStyles.shared.removeListener(_styles);
    super.dispose();
  }

  Future<void> _run(String action) async {
    final controller = SettingsScope.read(context);
    setState(() {
      _busy = action;
      _error = null;
    });
    try {
      await _request(controller, action, widget.id);
      if (mounted && action == 'uninstall') setState(() => _confirming = false);
    } catch (error) {
      if (mounted) setState(() => _error = _reason(error));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final entry = storeThemes(controller.themeList)
        .where((item) => item.id == widget.id && item.manifest != null)
        .firstOrNull;
    if (entry == null) return const SettingsLoading();
    return _page(context, entry);
  }

  Widget _page(BuildContext context, ThemeEntry entry) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final manifest = entry.manifest!;
    final busy = _busy != null;
    final meta = [?manifest.author, ...manifest.tags].where((part) => part.isNotEmpty).toList();
    final source = manifest.source;
    final usable = usableTheme(entry);
    final schemes = schemesOf(entry);
    final preview = previewProps(entry, schemes.length > 1 ? 'system' : defaultVariant(entry));
    final opener = SectionOpener.of(context);
    // App 還沒套用的部分（theme.css 裡還沒接上的掛勾、做不到的寫法）照實寫出來。
    final unapplied = usable ? unappliedNote(entry, css: ThemeStyles.shared.cssOf(entry)) : null;
    final scopeNote = [
      schemes.length > 1 ? '支持浅色与深色' : '仅提供${schemes.firstOrNull == 'dark' ? '深色' : '浅色'}',
      if (hasTerminalColors(entry)) '附带终端配色',
    ].join('，');

    Widget problem(String text) => Padding(
      padding: EdgeInsets.only(top: 10 * k),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: TapIconView(TapIcon.circleAlert, size: 14 * k, color: c.destructive),
          ),
          Expanded(
            child: Text(text, style: TapText.sans(11.6071, height: 17.4107, color: c.destructive)),
          ),
        ],
      ),
    );

    final active = _activeThemeId(SettingsScope.of(context)) == entry.id;
    final controller = SettingsScope.read(context);
    final actions = <Widget>[
      if (!entry.installed)
        if (entry.problems.isEmpty)
          TapButton(
            label: '安装',
            icon: TapIcon.download,
            iconSize: 15 * k,
            primary: true,
            busy: _busy == 'install',
            onPressed: busy ? null : () => unawaited(_run('install')),
          )
        else
          const SizedBox.shrink()
      else ...[
        if (usable) ...[
          if (active)
            const _StatusPill(label: '当前使用', brand: true)
          else
            TapButton(
              label: '使用',
              icon: TapIcon.check,
              iconSize: 15 * k,
              primary: true,
              onPressed: () => controller.stage(DraftPref.theme, entry.id),
            ),
          if (opener != null)
            TapButton(
              label: '前往外观选用',
              icon: TapIcon.palette,
              iconSize: 15 * k,
              onPressed: () => opener(SectionId.appearance),
            ),
        ] else if (entry.problems.isEmpty && !entry.enabled)
          TapButton(
            label: '启用',
            primary: true,
            busy: _busy == 'enable',
            onPressed: busy ? null : () => unawaited(_run('enable')),
          ),
        if (_confirming)
          Semantics(
            container: true,
            child: Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('卸载后选用该主题的设备将恢复默认主题；重新安装后可再次选用', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
                ArmedDangerButton(label: '卸载', onPressed: busy ? null : () => unawaited(_run('uninstall'))),
                // 自己一個語意節點：避免「取消」併進外層與說明句合成同一個節點而無法依標籤命中。
                Semantics(
                  container: true,
                  child: TapButton(label: '取消', onPressed: () => setState(() => _confirming = false)),
                ),
              ],
            ),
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
          Padding(
            padding: EdgeInsets.only(bottom: 14 * k),
            child: ThemeSwatch(colors: preview.colors, split: preview.split, large: true),
          ),
          // 詳情頁標題、描述、說明與按鈕統一與大預覽左緣對齊。
          _NameLine(name: manifest.name, version: manifest.version, large: true),
          if (meta.isNotEmpty) _Meta(parts: meta),
          if ((manifest.description ?? '').isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: 12 * k),
              child: Text(manifest.description!, style: TapText.sans(12.0714, height: 19.9179, color: c.fg2)),
            ),
          if (source != null && source.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: 8 * k),
              child: _Source(url: source),
            ),
          Padding(
            padding: EdgeInsets.only(top: 10 * k),
            child: _Note('$scopeNote。主题安装在服务器上，所有设备共用；选用、深浅与终端配色请在「本设备 → 外观」中设置。'),
          ),
          if (entry.problems.isNotEmpty) problem(entry.problems.join('；')),
          if (unapplied != null)
            Padding(
              padding: EdgeInsets.only(top: 10 * k),
              child: _Note(unapplied),
            ),
          Padding(
            padding: EdgeInsets.only(top: 14 * k),
            child: Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: actions,
            ),
          ),
          if (_error != null) problem(_error!),
        ],
      ),
    );
  }
}

/// 出處（`.theme-source`）：外部連結的圖示、「参考」與連結（品牌色，交給系統的瀏覽器打開）。
class _Source extends StatelessWidget {
  const _Source({required this.url});

  final String url;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final shown = url.replaceFirst(RegExp(r'^https?://'), '');
    return Padding(
      padding: EdgeInsets.only(bottom: 4 * k),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2.2 * k),
            child: TapIconView(TapIcon.externalLink, size: 13 * k, color: c.mutedFg),
          ),
          Flexible(
            child: FocusTap(
              onTap: () => unawaited(openUrl(context, url)),
              unit: k,
              space: false,
              child: Semantics(
                container: true,
                link: true,
                label: '参考 $shown',
                excludeSemantics: true,
                onTap: () => unawaited(openUrl(context, url)),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => unawaited(openUrl(context, url)),
                  child: Text.rich(
                    TextSpan(
                      children: [
                        const TextSpan(text: '参考 '),
                        TextSpan(
                          text: shown,
                          style: TextStyle(
                            color: c.brand,
                            decoration: TextDecoration.underline,
                            decorationColor: c.brand,
                          ),
                        ),
                      ],
                    ),
                    style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 名稱底下的作者與標籤（`.plugin-meta`）：12×縮放的淡色字，中間 3 的圓點，隔 6、換行時隔 4。
class _Meta extends StatelessWidget {
  const _Meta({required this.parts});

  final List<String> parts;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final small = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    return Padding(
      padding: EdgeInsets.only(top: 4 * k),
      child: Wrap(
        spacing: 6 * k,
        runSpacing: 4 * k,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final (index, part) in parts.indexed) ...[
            if (index > 0)
              Opacity(
                opacity: 0.55,
                child: Container(
                  width: 3 * k,
                  height: 3 * k,
                  decoration: BoxDecoration(color: c.mutedFg, shape: BoxShape.circle),
                ),
              ),
            Text(part, style: small),
          ],
        ],
      ),
    );
  }
}

/// 內建官方預設主題「Claude」詳情頁：大預覽、名稱與「官方默认」標籤、作者與說明（選用與深淺切換位於「本设备 → 外观」）。
class ClaudeThemePage extends StatelessWidget {
  const ClaudeThemePage({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final active = _activeThemeId(controller) == defaultTheme;
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final manifest = builtinClaudeEntry.manifest!;
    final opener = SectionOpener.of(context);
    return DefaultTextStyle.merge(
      style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.only(bottom: 14 * k),
            child: ThemeSwatch(colors: claudePreview['light']!, split: claudePreview['dark'], large: true),
          ),
          const _NameLine(
            name: 'Claude',
            badge: _OfficialBadge(label: '官方默认', brand: true),
            large: true,
          ),
          _Meta(parts: [?manifest.author, ...manifest.tags]),
          Padding(
            padding: EdgeInsets.only(top: 12 * k),
            child: Text(manifest.description!, style: TapText.sans(12.0714, height: 19.9179, color: c.fg2)),
          ),
          if (manifest.source != null && manifest.source!.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: 8 * k),
              child: _Source(url: manifest.source!),
            ),
          Padding(
            padding: EdgeInsets.only(top: 10 * k),
            child: const _Note('支持浅色与深色，附带终端配色。内置主题始终可用，深浅与终端配色可在「本设备 → 外观」中调整。'),
          ),
          Padding(
            padding: EdgeInsets.only(top: 14 * k),
            child: Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (active)
                  const _StatusPill(label: '当前使用', brand: true)
                else
                  TapButton(
                    label: '使用',
                    icon: TapIcon.check,
                    iconSize: 15 * k,
                    primary: true,
                    onPressed: () => controller.stage(DraftPref.theme, defaultTheme),
                  ),
                if (opener != null)
                  TapButton(
                    label: '前往外观选用',
                    icon: TapIcon.palette,
                    iconSize: 15 * k,
                    onPressed: () => opener(SectionId.appearance),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 內建備選主題「经典」（原有預設）詳情頁：大預覽、名稱與「官方备选」標籤及說明（選用與深淺切換位於「本设备 → 外观」）。
class OfficialThemePage extends StatelessWidget {
  const OfficialThemePage({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final active = _activeThemeId(controller) == officialTheme;
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final opener = SectionOpener.of(context);
    return DefaultTextStyle.merge(
      style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.only(bottom: 14 * k),
            child: ThemeSwatch(colors: officialPreview['light']!, split: officialPreview['dark'], large: true),
          ),
          const _NameLine(
            name: '经典',
            badge: _OfficialBadge(label: '官方备选'),
            large: true,
          ),
          const _Meta(parts: ['Tap-Code', '浅色', '深色']),
          Padding(
            padding: EdgeInsets.only(top: 12 * k),
            child: Text(
              'Tap-Code 原有默认主题，作为内置备选保留：浅色为白底、中性灰与紫罗兰强调色，深色为深灰底。内置主题始终可用，不能卸载。',
              style: TapText.sans(12.0714, height: 19.9179, color: c.fg2),
            ),
          ),
          Padding(
            padding: EdgeInsets.only(top: 10 * k),
            child: const _Note('支持浅色与深色。深浅切换可在「本设备 → 外观」中调整。'),
          ),
          Padding(
            padding: EdgeInsets.only(top: 14 * k),
            child: Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (active)
                  const _StatusPill(label: '当前使用', brand: true)
                else
                  TapButton(
                    label: '使用',
                    icon: TapIcon.check,
                    iconSize: 15 * k,
                    primary: true,
                    onPressed: () => controller.stage(DraftPref.theme, officialTheme),
                  ),
                if (opener != null)
                  TapButton(
                    label: '前往外观选用',
                    icon: TapIcon.palette,
                    iconSize: 15 * k,
                    onPressed: () => opener(SectionId.appearance),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 灰底的一句說明（跟插件頁的 `.plugin-paused` 同一個樣子）。
class _Note extends StatelessWidget {
  const _Note(this.text);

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
