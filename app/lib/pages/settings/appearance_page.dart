// 設定的「外观」（web/src/Settings.tsx 的 AppearancePage、web/src/FontSheet.tsx、web/src/ThemeStore.tsx 的
// ThemePreview）：主題（官方的「默认」與主題商店裡裝好、能用的主題）、選著的主題的深淺、像素小圖、介面與對話的字號與字體、
// 終端的字號與等寬字體；電腦上另有對話寬度與「开的终端」。改的都先記在草稿，按「保存」才生效。
// 字體都打包了（lib/theme/fonts.dart），每一種用自己的字形寫名稱與樣字；「系统」「系统等宽」只有 iOS、macOS、Windows 的原生版用得到，
// 其他平台那一項底下的說明寫明以哪一種顯示（lib/logic/view_prefs.dart 的 fontNote）。
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/widgets.dart';

import '../../cli/index.dart' show clis;
import '../../logic/settings_draft.dart';
import '../../logic/settings_nav.dart' show SectionId;
import '../../logic/themes.dart'
    show
        claudePreview,
        claudeVariant,
        defaultTerminalColorsOn,
        defaultTheme,
        hasTerminalColors,
        installedThemes,
        isLegacyThemeMode,
        isOfficial,
        officialTheme,
        officialVariant,
        previewProps,
        schemesOf,
        terminalColorsOn,
        variantOf;
import '../../logic/view_prefs.dart';
import '../../theme/builtin_themes.dart' show builtinClaudeEntry;
import '../../theme/theme.dart';
import '../../ui/css_lines.dart';
import '../../ui/dashed_border.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/sheet.dart';
import '../../ui/theme_swatch.dart';
import '../../ui/ui_scale.dart';
import 'parts.dart';
import 'settings.dart';

/// 字體欄位（FontSheet.tsx 的 FontSlot）：介面、對話、等寬。
enum FontSlot { ui, chat, mono }

const _follow = (id: 'ui', name: '跟随界面', kind: 'sans', note: '和界面用同一种字体');

/// 各欄位能選的字體：介面不用宋體；等寬欄位只列等寬字體；對話多一個「跟随界面」。
List<FontChoice> fontChoices(FontSlot slot) => switch (slot) {
  FontSlot.mono => [
    for (final font in fonts)
      if (font.kind == 'mono') font,
  ],
  FontSlot.ui => [
    for (final font in fonts)
      if (font.kind != 'serif') font,
  ],
  FontSlot.chat => [_follow, ...fonts],
};

/// 用這個字體寫字的樣式（網頁端照 font.family 寫名稱與樣字）：「跟随界面」是現在的介面字體。
TextStyle fontStyle(String id, double size, {double? height, FontWeight weight = FontWeight.w400, Color? color}) =>
    _faceOf(id).style(size, height: height, weight: weight, color: color);

TapFace _faceOf(String id) => id == 'ui' ? TapText.ui : faceFor(id, system: systemFontsUsable);

/// 載入這幾種字體用的字型（網頁端 FontSheet 打開時的 loadFont）：載好之後字自己換過來。
void _loadFaces(Iterable<String> ids) => FontAssets.loadAll({for (final id in ids) _faceOf(id).family});

/// 官方「默认」的小預覽顏色（themes.ts 的 OFFICIAL_PREVIEW）。
typedef PreviewColors = ({Color bg, Color surface, Color fg, Color accent, Color bubble, Color border});

const officialPreview = <String, PreviewColors>{
  'light': (
    bg: Color(0xffffffff),
    surface: Color(0xfff8f8fa),
    fg: Color(0xff09090b),
    accent: Color(0xff6d5bd0),
    bubble: Color(0xffe9e5fb),
    border: Color(0xffe4e4e7),
  ),
  'dark': (
    bg: Color(0xff18181d),
    surface: Color(0xff131317),
    fg: Color(0xfffafafa),
    accent: Color(0xff7c6be0),
    bubble: Color(0xff3b3366),
    border: Color(0xff2e2e35),
  ),
};

/// 主題的小預覽（ThemeStore.tsx 的 ThemePreview）：左邊側欄三條（第三條是強調色），右邊一個氣泡、兩行字、一顆按鈕；
/// 跟隨系統時右下半邊是深色。
class ThemePreview extends StatelessWidget {
  const ThemePreview({super.key, required this.variant});

  /// light、dark、system。
  final String variant;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final split = variant == 'system';
    final colors = officialPreview[split ? 'light' : variant]!;
    return AspectRatio(
      aspectRatio: 3 / 2,
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(color: split ? c.border : colors.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusSm * 7 / 8, 1) * k),
          child: CustomPaint(painter: _PreviewPainter(colors, split ? officialPreview['dark'] : null, k)),
        ),
      ),
    );
  }
}

class _PreviewPainter extends CustomPainter {
  _PreviewPainter(this.colors, this.split, this.k);

  final PreviewColors colors;
  final PreviewColors? split;
  final double k;

  void _scene(Canvas canvas, Size size, PreviewColors p) {
    final w = size.width;
    final h = size.height;
    canvas.drawRect(Offset.zero & size, Paint()..color = p.bg);
    // 側欄：28% 寬，內距 18% 14%（照側欄的寬），三條 7% 高、間隔 9%。
    final side = w * 0.28;
    canvas.drawRect(Rect.fromLTWH(0, 0, side, h), Paint()..color = p.surface);
    canvas.drawRect(Rect.fromLTWH(side - k, 0, k, h), Paint()..color = p.border);
    final padX = side * 0.14;
    final padY = side * 0.18;
    final inner = h - padY * 2;
    final bar = (inner * 0.07).clamp(2.0, double.infinity);
    final gap = inner * 0.09;
    for (var index = 0; index < 3; index++) {
      final paint = Paint()..color = index == 2 ? p.accent : p.fg.withValues(alpha: 0.22);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(padX, padY + index * (bar + gap), side - padX * 2 - k, bar),
          const Radius.circular(2),
        ),
        paint,
      );
    }
    // 主區：內距 12% 10%（照主區的寬）。
    final main = w - side;
    final left = side + main * 0.10;
    final top = main * 0.12;
    final width = main - main * 0.20;
    final height = h - top * 2;
    final rowGap = height * 0.09;
    final bubbleW = width * 0.46;
    final bubbleH = height * 0.16;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(left + width - bubbleW, top, bubbleW, bubbleH),
        Radius.circular(TapSizes.radiusXs * 4 / 5 * k),
      ),
      Paint()..color = p.bubble,
    );
    final line = (height * 0.07).clamp(2.0, double.infinity);
    final first = top + bubbleH + rowGap;
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(left, first, width * 0.86, line), const Radius.circular(2)),
      Paint()..color = p.fg.withValues(alpha: 0.7),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(left, first + line + rowGap, width * 0.58, line), const Radius.circular(2)),
      Paint()..color = p.fg.withValues(alpha: 0.35),
    );
    final buttonW = width * 0.18;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(left + width - buttonW, top + height - bubbleH, buttonW, bubbleH),
        const Radius.circular(999),
      ),
      Paint()..color = p.accent,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    _scene(canvas, size, colors);
    final dark = split;
    if (dark == null) return;
    canvas.save();
    canvas.clipPath(
      Path()
        ..moveTo(size.width, 0)
        ..lineTo(size.width, size.height)
        ..lineTo(0, size.height)
        ..close(),
    );
    _scene(canvas, size, dark);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PreviewPainter old) => old.colors != colors || old.split != split || old.k != k;
}

/// 主題選擇裡的一格（`.theme-option`）：預覽與名稱；選中以單層 1.5px 品牌色邊框與淡底突顯，未選中浮於 `panelBg`。
class ThemeOption extends StatelessWidget {
  const ThemeOption({
    super.key,
    required this.selected,
    required this.label,
    required this.child,
    required this.onTap,
    this.store = false,
    this.traverse = true,
  });

  final bool selected;
  final String label;
  final Widget child;
  final VoidCallback onTap;

  /// 在 Tab 的順序裡：主題是一組 radio（`input[type=radio]`），只有選中的那一個在（見 [RadioKeys]）。
  final bool traverse;

  /// 「主题商店」那一格：虛線框、沒有底色、灰字。
  final bool store;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final radius = BorderRadius.circular(TapSizes.radiusMd * k);
    final body = Container(
      padding: EdgeInsets.fromLTRB(6 * k, 6 * k, 6 * k, 8 * k),
      decoration: BoxDecoration(
        color: store
            ? null
            : selected
            ? c.brandSoft
            : c.panelBg,
        border: store ? null : Border.all(color: selected ? c.brand : c.border, width: selected ? 1.5 * k : k),
        borderRadius: radius,
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        spacing: 6 * k,
        children: [
          child,
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(11.6071, height: 17.4107, color: store ? c.mutedFg : (selected ? c.fg : c.fg2)),
          ),
        ],
      ),
    );
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusMd * k,
      unit: k,
      traverse: traverse,
      child: Semantics(
        container: true,
        button: true,
        inMutuallyExclusiveGroup: !store,
        checked: store ? null : selected,
        label: label,
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: store
              ? CustomPaint(foregroundPainter: DashedBorder(c.border, k, TapSizes.radiusMd * k), child: body)
              : body,
        ),
      ),
    );
  }
}

class AppearancePage extends StatelessWidget {
  const AppearancePage({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final wide = !UiScale.mobileOf(context);
    // 主題：內建預設「Claude」排第一，原預設「经典」作為備選排第二，再接著主題商店裡裝了、能用的其他主題；
    // 選著的主題被卸載時回退為預設「Claude」。
    controller.themes.ensure();
    final installed = installedThemes(controller.themeList);
    final chosen = controller.value<String>(DraftPref.theme);
    final variants = controller.value<Map<String, String>>(DraftPref.themeVariants);
    final terminals = controller.value<Map<String, bool>>(DraftPref.terminalColors);
    final shownEntry = chosen == defaultTheme || isLegacyThemeMode(chosen) || isOfficial(chosen)
        ? null
        : installed.where((entry) => entry.id == chosen).firstOrNull;
    final shownTheme = shownEntry?.id ?? (isOfficial(chosen) ? officialTheme : defaultTheme);
    final themeIds = [defaultTheme, officialTheme, for (final entry in installed) entry.id];
    final picked = themeIds.indexOf(shownTheme);
    Widget radio(Widget option) => RadioKeys(
      count: themeIds.length,
      selected: picked,
      group: #theme,
      onSelect: (next) => controller.stage(DraftPref.theme, themeIds[next]),
      child: option,
    );
    // 選著的主題有深淺兩套（Claude 與 经典 皆支援）：下面一列直接切換，跟主題頁同一個設定。
    final variant = shownEntry != null
        ? variantOf(shownEntry, variants)
        : shownTheme == officialTheme
        ? officialVariant(variants)
        : claudeVariant(variants);
    final canSwitch = shownEntry == null || schemesOf(shownEntry).length > 1;
    final claudeShown = claudeVariant(variants);
    final officialShown = officialVariant(variants);
    final activeTerminalEntry = shownEntry ?? (shownTheme == defaultTheme ? builtinClaudeEntry : null);
    final canTerminalColors = activeTerminalEntry != null && hasTerminalColors(activeTerminalEntry);
    final terminalOn = canTerminalColors && terminalColorsOn(shownTheme, terminals);
    // 三列的值用選的字體寫：草稿裡選了還沒載入的先載入。
    _loadFaces([
      for (final key in [DraftPref.uiFont, DraftPref.chatFont, DraftPref.monoFont]) controller.value<String>(key),
    ]);
    Widget fontRow(FontSlot slot, String title, String setting) {
      if (kIsWeb) {
        return SettingRow(
          title: title,
          note: '网页版使用固定字体，减少下载量。原生应用支持更换字体。',
          trailing: Text(
            slot == FontSlot.mono ? 'Inconsolata' : 'Inter · 思源黑体',
            style: TapText.sans(12.5357, color: c.mutedFg),
          ),
        );
      }
      final key = switch (slot) {
        FontSlot.ui => DraftPref.uiFont,
        FontSlot.chat => DraftPref.chatFont,
        FontSlot.mono => DraftPref.monoFont,
      };
      final id = controller.value<String>(key);
      final font = id == 'ui' ? null : fontOf(id);
      return SettingLink(
        title: title,
        value: font?.name ?? '跟随界面',
        valueStyle: fontStyle(id, 12.5357, height: 18.8036, color: c.mutedFg),
        onTap: () => showFontSheet(context, slot),
      );
    }

    return SettingsSections(
      children: [
        SettingAnchor(
          ids: const {'theme'},
          child: SettingsSection(
            title: '主题',
            icon: TapIcon.palette,
            card: false,
            note: '选用主题、深浅与终端配色仅保存在当前设备；默认使用 Claude 主题（深浅跟随系统，终端配色默认关闭），「经典」为原有默认备选',
            children: [
              LayoutBuilder(
                builder: (context, box) {
                  // 一行幾格：每格至少 92×縮放、隔 8（`repeat(auto-fill, minmax(…, 1fr))`）。
                  final gap = 8 * k;
                  final columns = ((box.maxWidth + gap) / (92 * 13 / 14 + gap)).floor().clamp(1, 12);
                  final width = (box.maxWidth - gap * (columns - 1)) / columns;
                  return Wrap(
                    spacing: gap,
                    runSpacing: gap,
                    children: [
                      SizedBox(
                        width: width,
                        child: radio(
                          ThemeOption(
                            selected: shownTheme == defaultTheme,
                            label: 'Claude',
                            traverse: picked <= 0,
                            onTap: () => controller.stage(DraftPref.theme, defaultTheme),
                            child: ThemeSwatch(
                              colors: claudePreview[claudeShown == 'dark' ? 'dark' : 'light']!,
                              split: claudeShown == 'system' ? claudePreview['dark'] : null,
                              fill: true,
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: width,
                        child: radio(
                          ThemeOption(
                            selected: shownTheme == officialTheme,
                            label: '经典',
                            traverse: picked == 1,
                            onTap: () => controller.stage(DraftPref.theme, officialTheme),
                            child: ThemePreview(variant: officialShown),
                          ),
                        ),
                      ),
                      for (final (index, entry) in installed.indexed)
                        SizedBox(
                          width: width,
                          child: radio(
                            ThemeOption(
                              selected: shownTheme == entry.id,
                              label: entry.manifest!.name,
                              traverse: picked == index + 2,
                              onTap: () => controller.stage(DraftPref.theme, entry.id),
                              child: Builder(
                                builder: (context) {
                                  final preview = previewProps(entry, variantOf(entry, variants));
                                  return ThemeSwatch(colors: preview.colors, split: preview.split, fill: true);
                                },
                              ),
                            ),
                          ),
                        ),
                      if (controller.canOpen(SectionId.themes))
                        SizedBox(
                          width: width,
                          height: _optionHeight(width, k),
                          child: ThemeOption(
                            store: true,
                            selected: false,
                            label: '主题商店',
                            onTap: () => openSection(context, SectionId.themes),
                            child: TapIconView(TapIcon.store, size: 18, color: c.mutedFg),
                          ),
                        ),
                    ],
                  );
                },
              ),
              if (canSwitch)
                SettingRow(
                  title: '深浅',
                  inCard: false,
                  trailing: SettingsSeg<String>(
                    label: '深浅',
                    value: variant,
                    options: const [('light', '浅色'), ('dark', '深色'), ('system', '跟随系统')],
                    onChanged: (value) => controller.stage(DraftPref.themeVariants, {...variants, shownTheme: value}),
                  ),
                )
              else
                SettingRow(
                  title: '深浅',
                  inCard: false,
                  note: '此主题仅提供${schemesOf(shownEntry).firstOrNull == 'dark' ? '深色' : '浅色'}',
                ),
              if (canTerminalColors)
                Padding(
                  padding: EdgeInsets.only(top: 6 * k),
                  child: SettingAnchor(
                    ids: const {'theme-terminal'},
                    child: SettingsCard(
                      children: [
                        SettingSwitch(
                          title: '终端配色',
                          note: terminalOn ? '终端同步使用当前主题配色' : '终端保持原生深色窗口',
                          value: terminalOn,
                          onChanged: (next) {
                            final rest = {...terminals}..remove(shownTheme);
                            controller.stage(
                              DraftPref.terminalColors,
                              next == defaultTerminalColorsOn(shownTheme) ? rest : {...rest, shownTheme: next},
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
        SettingAnchor(
          ids: const {'mascots'},
          child: SettingsSection(
            note:
                '${clis.map((cli) => '${cli.name} 是${cli.mascotName.isNotEmpty && cli.mascotName.codeUnitAt(0) < 128 ? ' ' : ''}${cli.mascotName}').join('，')}：侧栏的标志、新会话页、蹲在输入卡上、工作中与空白处，跟着正在看的会话换；每个主题都有',
            children: [
              SettingSwitch(
                title: '像素小图',
                value: controller.value<bool>(DraftPref.mascots),
                onChanged: (on) => controller.stage(DraftPref.mascots, on),
              ),
            ],
          ),
        ),
        SettingsSection(
          title: '界面',
          icon: TapIcon.monitor,
          note: '侧栏、标题、输入卡、菜单与按键一起变',
          children: [
            SettingAnchor(
              ids: const {'ui-size'},
              radius: 0,
              child: SettingStepper(
                title: '字号',
                value: controller.value<int>(DraftPref.uiSize),
                min: 5,
                max: 17,
                less: '缩小界面',
                more: '放大界面',
                onChanged: (size) => controller.stage(DraftPref.uiSize, size),
              ),
            ),
            SettingAnchor(ids: const {'ui-font'}, radius: 0, child: fontRow(FontSlot.ui, '字体', 'ui-font')),
            SettingAnchor(
              ids: const {'ui-weight'},
              radius: 0,
              child: SettingRow(
                title: '字重',
                note: '界面与对话的文字一起变粗；等宽字体不变',
                trailing: SettingsSeg<String>(
                  label: '字重',
                  value: controller.value<String>(DraftPref.fontWeight),
                  options: const [('regular', '标准'), ('medium', '中等'), ('bold', '较粗')],
                  onChanged: (value) => controller.stage(DraftPref.fontWeight, value),
                ),
              ),
            ),
          ],
        ),
        SettingsSection(
          title: '对话',
          icon: TapIcon.messageSquare,
          note: wide ? '宽度跟随页面时随窗口与侧栏变化；适中一行字数最好读' : '对话视图的正文与你的消息',
          children: [
            SettingAnchor(
              ids: const {'chat-size'},
              radius: 0,
              child: SettingStepper(
                title: '字号',
                value: controller.value<int>(DraftPref.chatSize),
                min: 5,
                max: 22,
                less: '缩小对话字号',
                more: '放大对话字号',
                onChanged: (size) => controller.stage(DraftPref.chatSize, size),
              ),
            ),
            SettingAnchor(ids: const {'chat-font'}, radius: 0, child: fontRow(FontSlot.chat, '字体', 'chat-font')),
            if (wide)
              SettingAnchor(
                ids: const {'chat-width'},
                radius: 0,
                child: SettingRow(
                  title: '宽度',
                  trailing: SettingsSeg<String>(
                    label: '对话宽度',
                    value: controller.value<String>(DraftPref.chatWidth),
                    options: const [('readable', '适中'), ('wide', '较宽'), ('full', '跟随页面')],
                    onChanged: (value) => controller.stage(DraftPref.chatWidth, value),
                  ),
                ),
              ),
          ],
        ),
        SettingsSection(
          title: '终端',
          icon: TapIcon.squareTerminal,
          note: '也可以在终端上双指缩放。等宽字体也用于代码块与命令',
          children: [
            SettingAnchor(
              ids: const {'term-size'},
              radius: 0,
              child: SettingStepper(
                title: '字号',
                value: controller.value<int>(DraftPref.fontSize),
                min: 5,
                max: 22,
                less: '缩小终端字号',
                more: '放大终端字号',
                onChanged: (size) => controller.stage(DraftPref.fontSize, size),
              ),
            ),
            SettingAnchor(ids: const {'mono-font'}, radius: 0, child: fontRow(FontSlot.mono, '等宽字体', 'mono-font')),
            if (wide)
              SettingRow(
                title: '开的终端',
                note: '会话里另外开的终端放在右侧栏的「终端」，或对话下面（可以拖高度）',
                trailing: SettingsSeg<String>(
                  label: '开的终端放在哪里',
                  value: controller.value<String>(DraftPref.shellDock),
                  options: const [('side', '右侧栏'), ('bottom', '对话下面')],
                  onChanged: (value) => controller.stage(DraftPref.shellDock, value),
                ),
              ),
          ],
        ),
        SettingAnchor(
          ids: const {'weave'},
          child: SettingsSection(
            title: '织线',
            note: '以颜色表示步骤类型、以宽度表示用时。对话织带显示在每一轮的步骤上方，默认关闭；团队流程「按时间」的布面默认开启，关闭后显示为列表',
            children: [
              SettingSwitch(
                title: '对话织带',
                value: controller.value<bool>(DraftPref.weave),
                onChanged: (on) => controller.stage(DraftPref.weave, on),
              ),
              SettingSwitch(
                title: '团队流程布面',
                value: controller.value<bool>(DraftPref.weaveCloth),
                onChanged: (on) => controller.stage(DraftPref.weaveCloth, on),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 有預覽的那一格多高（「主题商店」那一格跟它一樣高，`display: grid` 撐齊）：上下內距、預覽（寬的 2/3）、間隔、名稱。
  static double _optionHeight(double width, double k) =>
      2 * k + 6 * k + (width - 12 * k - 2 * k) * 2 / 3 + 6 * k + 17.4107 + 8 * k;
}

/// 從「外观」打開另一類（「主题商店」那一格）：手機推入那一類，電腦換到那一類。
void openSection(BuildContext context, SectionId id) {
  final open = SectionOpener.of(context);
  if (open != null) open(id);
}

/// 挑字體（FontSheet.tsx）：每種字體用自己的字形顯示名稱與一行樣字，選了立刻記進草稿，可以來回比較。
/// 手機統一走 `pushLevel`（左上 `‹ 外观`、右上 `×` 導覽一致）；電腦維持置中彈窗以與網頁端一致。
Future<void> showFontSheet(BuildContext context, FontSlot slot) {
  if (kIsWeb) return Future.value();
  const titles = {FontSlot.ui: '界面字体', FontSlot.chat: '对话字体', FontSlot.mono: '等宽字体'};
  final title = titles[slot]!;
  if (UiScale.mobileOf(context)) {
    return pushLevel(
      context,
      title: title,
      back: '外观',
      builder: (_) => _FontSheet(slot: slot),
    );
  }
  final controller = SettingsScope.read(context);
  return showSheet<void>(
    context,
    title: title,
    builder: (_) => SettingsScope(
      controller: controller,
      child: _FontSheet(slot: slot),
    ),
  );
}

class _FontSheet extends StatefulWidget {
  const _FontSheet({required this.slot});

  final FontSlot slot;

  @override
  State<_FontSheet> createState() => _FontSheetState();
}

class _FontSheetState extends State<_FontSheet> {
  @override
  void initState() {
    super.initState();
    // 打開時把列出的字型都載入，樣字才是真的字形（網頁端 FontSheet 的 useEffect）。
    _loadFaces([for (final font in fontChoices(widget.slot)) font.id]);
  }

  FontSlot get slot => widget.slot;

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    const hints = {
      FontSlot.ui: '侧栏、标题、输入卡与菜单。中文跟着系统的中文字体。',
      FontSlot.chat: '对话视图的正文与你的消息，代码块仍用等宽字体。',
      FontSlot.mono: '终端、代码块与命令。字宽决定终端一行放得下几列。',
    };
    final key = switch (slot) {
      FontSlot.ui => DraftPref.uiFont,
      FontSlot.chat => DraftPref.chatFont,
      FontSlot.mono => DraftPref.monoFont,
    };
    final value = controller.value<String>(key);
    final media = MediaQuery.of(context);
    final fonts = fontChoices(slot);
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(0, 6 * k, 0, 12 * k),
          child: CssLines(
            lineHeight: 18.5714,
            child: Text(hints[slot]!, style: TapText.sans(11.6071, height: 18.5714, color: c.mutedFg)),
          ),
        ),
        // 字體是一組 radio（`.font-list` 的 `input[type=radio]`）：Tab 只停選中的那一個，方向鍵換字體、焦點跟著。
        RadioKeys(
          count: fonts.length,
          selected: fonts.indexWhere((font) => font.id == value),
          onSelect: (next) => controller.stage(key, fonts[next].id),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, font) in fonts.indexed) ...[
                _FontOption(
                  font: font,
                  selected: value == font.id,
                  // 沒有選中的（存著的字體已經不在清單裡）時停第一個（瀏覽器的 radio 也是）。
                  traverse: value == font.id || (index == 0 && !fonts.any((font) => font.id == value)),
                  onTap: () => controller.stage(key, font.id),
                ),
                SizedBox(height: (index == fonts.length - 1 ? 8 : 6) * k),
              ],
            ],
          ),
        ),
      ],
    );
    final bottom = media.viewInsets.bottom > media.padding.bottom ? media.viewInsets.bottom : media.padding.bottom;
    // `.sheet-body` 上面不留白：說明（`.font-hint`）緊接在標題列下面 6，跟清單隔 12；清單（`.font-list`）一張隔 6、
    // 最後留 8。
    return SingleChildScrollView(padding: EdgeInsets.fromLTRB(20 * k, 0, 20 * k, 20 * k + bottom), child: content);
  }
}

class _FontOption extends StatelessWidget {
  const _FontOption({required this.font, required this.selected, required this.traverse, required this.onTap});

  final FontChoice font;
  final bool selected;
  final bool traverse;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final sample = font.kind == 'mono' ? 'ilI1 O0 => {} 你好' : 'Aa 永 你好，Tap-Code 0123';
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusLg * k,
      unit: k,
      traverse: traverse,
      child: Semantics(
        container: true,
        inMutuallyExclusiveGroup: true,
        checked: selected,
        button: true,
        label: font.name,
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            padding: EdgeInsets.symmetric(vertical: 11 * k, horizontal: 14 * k),
            decoration: BoxDecoration(
              color: selected ? c.brandSoft : c.panelBg,
              border: Border.all(color: selected ? c.brand : c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
            ),
            // 名稱與樣字（`.font-face`：隔 3），底下隔 2 是說明（grid 的 row-gap）；行高照網頁端的小數佔高（一張 82.4，
            // Flutter 取整數的行高會多 1.6，幾張下來越差越多）。
            child: Row(
              spacing: 12 * k,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      CssLines(
                        lineHeight: 19.3143,
                        child: Text(
                          font.name,
                          style: fontStyle(font.id, 14.8571, height: 19.3143, weight: FontWeight.w500, color: c.fg),
                        ),
                      ),
                      SizedBox(height: 3 * k),
                      CssLines(
                        lineHeight: 18.1071,
                        child: Text(
                          sample,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: fontStyle(font.id, 12.0714, height: 18.1071, color: c.fg2),
                        ),
                      ),
                      SizedBox(height: 2 * k),
                      CssLines(
                        lineHeight: 16.0179,
                        child: Text(
                          fontNote(
                            font,
                            system: systemFontsUsable,
                            web: kIsWeb,
                            windows: defaultTargetPlatform == TargetPlatform.windows,
                          ),
                          style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
                        ),
                      ),
                    ],
                  ),
                ),
                Opacity(
                  opacity: selected ? 1 : 0,
                  child: TapIconView(TapIcon.check, size: 16, stroke: 2, color: c.brand),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 打開設定的另一類（外觀的「主题商店」那一格）：手機推入、電腦在右邊換。
class SectionOpener extends InheritedWidget {
  const SectionOpener({super.key, required this.open, required super.child});

  /// [parser] 是換到「对话解析」時直接打開的那個 CLI。
  final void Function(SectionId id, {String? parser}) open;

  static void Function(SectionId id, {String? parser})? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<SectionOpener>()?.open;

  @override
  bool updateShouldNotify(SectionOpener old) => false;
}
