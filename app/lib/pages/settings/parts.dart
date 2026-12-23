// 設定頁共用的小零件。對應 web/src/SettingsParts.tsx（分組：小標題＋圓角卡片＋說明、開關列、步進列、分段選擇與
// 資訊列）、web/src/DeviceSettings.tsx 的 EntryRow、RenameForm、DangerAction 與 web/src/Settings.tsx 手機第一層的
// 分類列（`.settings-entry`）。樣式照 styles.css 的「設定：兩層分類」與 devices.css；數字照網頁端手機版量的
// （app/tool/spec/measure.mjs 的 settings 情境）。字級照觸控的介面大小（`--u` 是 13/14）寫，電腦上整個畫面放大
// 14/13；網頁端寫死的 CSS 像素乘 [cssPx]。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';

import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/agent_pages.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';

export '../../ui/agent_pages.dart'
    show
        SettingsSection,
        SettingsCard,
        SettingsLoading,
        SettingsEmptyState,
        CardFrame,
        SettingRow,
        SettingSwitch,
        DocPressable,
        DividerInset,
        setX,
        settingsTitleStyle,
        settingsNoteStyle;

/// 一頁設定的內容：小分類一個接一個，中間隔 22（`.settings-section + .settings-section`）；放在 `.doc-page` 裡的（对话解析
/// 每個 CLI 的那一頁）另加 flex 的 gap 12，是 [docPageGap]。
class SettingsSections extends StatelessWidget {
  const SettingsSections({super.key, required this.children, this.gap = 22});

  final List<Widget> children;

  /// 段與段之間（CSS 像素，電腦上乘 cssPx）。
  final double gap;

  /// `.doc-page`（flex、gap 12）裡的小分類：外距不合併，12 加 22。
  static const docPageGap = 12.0 + 22;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, child) in children.indexed) ...[if (index > 0) SizedBox(height: gap * k), child],
      ],
    );
  }
}

/// 步進列（`StepperRow`）：右邊減號、等寬的數字、加號；到了範圍的兩端那一邊按不下。
class SettingStepper extends StatelessWidget {
  const SettingStepper({
    super.key,
    required this.title,
    required this.value,
    required this.min,
    required this.max,
    required this.less,
    required this.more,
    required this.onChanged,
  });

  final String title;
  final int value;
  final int min;
  final int max;

  /// 減號與加號的無障礙名稱（「缩小界面」「放大界面」）。
  final String less;
  final String more;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final hit = hitOf(context);
    return SettingRow(
      title: title,
      // 加號的筆畫右緣落在列的內距上（`.settings-card .stepper` 的 margin-right）。
      trailing: Transform.translate(
        offset: Offset(-((16 * k - hit) / 2 - 3.33 * k), 0),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 2 * k,
          children: [
            TouchHitPad(
              minWidth: 40,
              minHeight: 40,
              child: IconSquare(
                icon: TapIcon.minus,
                label: less,
                size: hit,
                glyph: 16,
                onTap: value <= min ? null : () => onChanged(value - 1),
              ),
            ),
            Semantics(
              liveRegion: true,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: 28 * k),
                child: Text(
                  '$value',
                  textAlign: TextAlign.center,
                  style: TapText.mono(13, color: c.fg),
                ),
              ),
            ),
            TouchHitPad(
              minWidth: 40,
              minHeight: 40,
              child: IconSquare(
                icon: TapIcon.plus,
                label: more,
                size: hit,
                glyph: 16,
                onTap: value >= max ? null : () => onChanged(value + 1),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 圖示按鈕（`.icon-button`）：見方、圓角 8，圖示是 --muted-fg；按著（滑鼠移上去）時底色 --muted、圖示變 --fg；
/// 停用時淡到 0.4。
class IconSquare extends StatefulWidget {
  const IconSquare({
    super.key,
    required this.icon,
    required this.label,
    required this.size,
    this.glyph = 18,
    this.onTap,
  });

  final TapIcon icon;
  final String label;
  final double size;
  final double glyph;
  final VoidCallback? onTap;

  @override
  State<IconSquare> createState() => _IconSquareState();
}

class _IconSquareState extends State<IconSquare> {
  var _hot = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.onTap != null;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * cssPx(context),
      onPress: (down) => setState(() => _hot = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: enabled ? (_) => setState(() => _hot = true) : null,
          onExit: (_) => setState(() => _hot = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _hot = true) : null,
            onTapUp: (_) => setState(() => _hot = false),
            onTapCancel: () => setState(() => _hot = false),
            onTap: widget.onTap,
            child: Opacity(
              opacity: enabled ? 1 : 0.4,
              child: AnimatedContainer(
                duration: TapMotion.fast,
                width: widget.size,
                height: widget.size,
                decoration: BoxDecoration(
                  color: _hot ? c.muted : c.muted.withValues(alpha: 0),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * cssPx(context)),
                ),
                alignment: Alignment.center,
                child: TapIconView(widget.icon, size: widget.glyph, color: _hot ? c.fg : c.mutedFg),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 列右邊的分段選擇（`.settings-seg`）：灰色軌道（--muted、圓角 10、內距 2），選中的那一段浮起來（頁面底色、淡淡的
/// 陰影、500；深色時是 --border-strong）。每一段一樣寬（`grid-auto-columns: 1fr`），照最寬的那一段。
class SettingsSeg<T> extends StatelessWidget {
  const SettingsSeg({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
    this.stretch = false,
    this.compact = false,
  });

  /// 整組的無障礙名稱（「深浅」「更新频道」）。
  final String label;
  final T value;
  final List<(T, String)> options;
  final ValueChanged<T>? onChanged;

  /// 撐滿可用的寬度（日誌頁一整排的來源選擇）。
  final bool stretch;

  /// 緊湊工具列模式（例如日誌頁與 30px 搜尋欄同行對齊）：維持原本 28×13/14 視覺高，觸控熱區由外層 [TouchHitPad] 外擴。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final theme = TapTheme.of(context);
    final k = cssPx(context);
    const size = 11.6071;
    final style = TapText.sans(size, height: 17.4107, color: c.fg2);
    final bold = TapText.sans(size, height: 17.4107, weight: FontWeight.w500, color: c.fg);
    // 每一段一樣寬：照最寬的那一段的字寬加左右 11×縮放。
    double widest = 0;
    for (final (_, text) in options) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: bold),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      widest = math.max(widest, painter.width);
      painter.dispose();
    }
    final cell = widest + 2 * 11 * 13 / 14;
    final at = options.indexWhere((entry) => entry.$1 == value);
    Widget segment(T option, String text) {
      final selected = option == value;
      // 網頁端每一段是 radio：只有選中的在 Tab 的順序裡（沒有選中的時是第一段），方向鍵換（[RadioKeys]）；外框離 1
      // （`.settings-seg label:has(input:focus-visible)`）。
      final first = at < 0 && option == options.first.$1;
      return Expanded(
        flex: stretch ? 1 : 0,
        child: FocusTap(
          onTap: onChanged == null ? null : () => onChanged!(option),
          traverse: selected || first,
          radius: TapSizes.radiusSm * k,
          unit: k,
          ring: const RingStyle(offset: 1),
          child: Semantics(
            container: true,
            inMutuallyExclusiveGroup: true,
            checked: selected,
            button: true,
            label: text,
            excludeSemantics: true,
            onTap: onChanged == null ? null : () => onChanged!(option),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onChanged == null ? null : () => onChanged!(option),
              // 主題的掛勾樣式（`[data-part="segment"]`，`.settings-seg label`，選中的是 selected）：底、圓角、陰影、字。
              child: ThemePart(
                part: 'segment',
                states: {if (selected) 'selected'},
                disabled: onChanged == null,
                effects: false,
                builder: (context, part) {
                  final color = selected ? (theme.dark ? c.borderStrong : c.panelBg) : null;
                  final radius = BorderRadius.circular(TapSizes.radiusSm * k);
                  final shadows = selected
                      ? theme.dark
                            ? [BoxShadow(color: const Color(0x33000000), offset: Offset(0, k), blurRadius: 2 * k)]
                            : [
                                BoxShadow(color: const Color(0x1f141413), offset: Offset(0, k), blurRadius: 2 * k),
                                BoxShadow(color: const Color(0x0d141413), offset: Offset(0, k), blurRadius: k),
                              ]
                      : null;
                  return AnimatedContainer(
                    duration: TapMotion.fast,
                    width: stretch ? null : cell,
                    constraints: BoxConstraints(minHeight: !compact && UiScale.touchOf(context) ? 34 : 28 * 13 / 14),
                    alignment: Alignment.center,
                    decoration: part.isEmpty
                        ? BoxDecoration(color: color, borderRadius: radius, boxShadow: shadows)
                        : PartSurface(
                            part,
                            color: color ?? const Color(0x00000000),
                            radius: radius,
                            shadows: shadows,
                            current: c.fg,
                            scale: k,
                          ).decoration(context),
                    child: Text(
                      PartText.text(part, text),
                      maxLines: 1,
                      softWrap: false,
                      style: PartText.style(part, selected ? bold : style),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
    }

    return RadioKeys(
      count: options.length,
      selected: at,
      onSelect: onChanged == null ? null : (index) => onChanged!(options[index].$1),
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        child: Container(
          padding: EdgeInsets.all(2 * k),
          decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
          child: Row(
            mainAxisSize: stretch ? MainAxisSize.max : MainAxisSize.min,
            spacing: 2 * k,
            children: [for (final (option, text) in options) segment(option, text)],
          ),
        ),
      ),
    );
  }
}

/// 唯讀的資訊列（`FactRow`）：左邊名稱，右邊靠右的值（13.5×縮放、灰；路徑用等寬字 12×縮放）；[missing] 時值是危險紅。
class FactRow extends StatelessWidget {
  const FactRow({super.key, required this.label, this.value, this.mono = false, this.child, this.missing = false});

  final String label;
  final String? value;

  /// 值是程式碼（`<code>`：等寬 12×縮放）。
  final bool mono;

  /// 值另外畫（夾著程式碼、兩行的指標）。
  final Widget? child;
  final bool missing;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = missing ? c.destructive : c.mutedFg;
    final value = this.value;
    return Semantics(
      container: true,
      label: label,
      child: Container(
        constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
        padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
        child: Row(
          spacing: 16 * k,
          children: [
            ExcludeSemantics(
              child: Text(label, style: TapText.sans(13, height: 19.5, color: c.fg)),
            ),
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: DefaultTextStyle.merge(
                  textAlign: TextAlign.right,
                  style: TapText.sans(12.5357, height: 18.8036, color: color),
                  child:
                      child ??
                      Text(
                        value ?? '',
                        textAlign: TextAlign.right,
                        style: mono
                            ? TapText.mono(11.1429, color: color)
                            : TapText.sans(12.5357, height: 18.8036, color: color),
                      ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 點了打開下一層的列（`button.setting-row.is-link`）：右邊寫現在的值與箭頭（字體列：值用那個字體寫）。
class SettingLink extends StatelessWidget {
  const SettingLink({super.key, required this.title, required this.value, this.valueStyle, required this.onTap});

  final String title;
  final String value;
  final TextStyle? valueStyle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return SettingRow(
      title: title,
      onTap: onTap,
      semantics: SemanticsProperties(button: true, label: '$title，$value', onTap: onTap),
      trailing: Transform.translate(
        offset: Offset(6 * k, 0),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 4 * k,
          children: [
            Text(value, style: valueStyle ?? TapText.sans(12.5357, height: 18.8036, color: c.mutedFg)),
            Opacity(opacity: 0.7, child: TapIconView(TapIcon.chevronRight, size: 16, color: c.mutedFg)),
          ],
        ),
      ),
    );
  }
}

/// 手機第一層的分類列與清單裡的一列（`.settings-entry`、DeviceSettings.tsx 的 EntryRow）：圖示方塊、名稱（可帶小標記）
/// 與圓點分隔的說明、右邊箭頭；點了打開那一項。[add] 是「添加服务器」「新建访问凭据」那一列（`.cred-add`：圖示方塊
/// 是品牌色的淡底、名稱是品牌色，沒有說明與箭頭）。
class SettingsEntry extends StatelessWidget implements DividerInset {
  const SettingsEntry({
    super.key,
    this.icon,
    this.iconWidget,
    required this.title,
    this.badge,
    this.meta = const [],
    this.label,
    this.add = false,
    this.trailing,
    required this.onTap,
  });

  final TapIcon? icon;

  /// 圖示另外畫（伺服器的圖示右下角有狀態點）。
  final Widget? iconWidget;
  final String title;

  /// 名稱後面的小標記（「本机」「本机所用」，`.cred-badge`）。
  final String? badge;
  final List<String> meta;

  /// 無障礙名稱（沒給時是名稱接說明）。
  final String? label;
  final bool add;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// 兩列都是分類列時線從圖示右邊開始（`.settings-entry + .settings-entry::before`）。
  @override
  double dividerLeft(BuildContext context) => (setX + 30 * 13 / 14 + 12) * cssPx(context);

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    const box = 30 * 13 / 14;
    final enabled = onTap != null;
    final name = TapText.sans(
      13.4643,
      height: 18.85,
      weight: FontWeight.w500,
      color: !enabled
          ? c.mutedFg
          : add
          ? c.brand
          : c.fg,
    );
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: label ?? [title, ...meta].join('，'),
      excludeSemantics: true,
      onTap: onTap,
      child: DocPressable(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 58 * 13 / 14),
          padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
          child: Row(
            spacing: 12 * k,
            children: [
              Container(
                width: box,
                height: box,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: add ? mix(c.brand, dark ? 0.18 : 0.11, c.surface, space: MixSpace.oklab) : c.bg,
                  border: Border.all(
                    color: add ? mix(c.brand, dark ? 0.35 : 0.25, c.border, space: MixSpace.oklab) : c.border,
                    width: k,
                  ),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child:
                    iconWidget ??
                    TapIconView(
                      icon ?? TapIcon.settings,
                      size: 16.5,
                      color: !enabled
                          ? c.mutedFg.withValues(alpha: 0.6)
                          : add
                          ? c.brand
                          : c.fg2,
                    ),
              ),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 1,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: name),
                        ),
                        if (badge != null)
                          Padding(
                            padding: EdgeInsets.only(left: 8 * k),
                            child: CredBadge(text: badge!),
                          ),
                      ],
                    ),
                    if (meta.isNotEmpty) MetaLine(parts: meta),
                  ],
                ),
              ),
              if (trailing != null)
                trailing!
              else if (!add && onTap != null)
                Transform.translate(
                  offset: Offset(6 * k, 0),
                  child: Opacity(opacity: 0.7, child: TapIconView(TapIcon.chevronRight, size: 16, color: c.mutedFg)),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 名稱後面的小標記（`.cred-badge`）：膠囊、品牌色 12% 的底、11×縮放、500。
class CredBadge extends StatelessWidget {
  const CredBadge({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 1.5 * k),
      decoration: BoxDecoration(
        color: mix(c.brand, dark ? 0.18 : 0.11, c.surface, space: MixSpace.oklab),
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Text(
        text,
        style: TapText.sans(
          10.2143,
          height: 15.0,
          weight: FontWeight.w500,
          color: mix(c.brand, dark ? 0.85 : 0.82, c.fg, space: MixSpace.oklab),
        ),
      ),
    );
  }
}

/// 圓點分隔的一行說明（`.settings-entry-meta`）：12×縮放、灰，高 12×縮放×1.45；前面幾段照原本的寬，最後一段放不下時
/// 截成「…」。最後一段至少留下第一個字加「…」（「执…」）：前面那幾段太長、把它擠到放不下時，從靠近它的那一段起各自截短
/// （網頁端用的系統字較窄，「执行机器」的主機名稱放得下、後面寫「执…」；App 打包的 Inter 較寬，照 CSS 只縮最後一段時它整個
/// 不見，連「…」也沒有）。截法照瀏覽器的 `text-overflow: ellipsis`，見 [ellipsize]。
class MetaLine extends StatelessWidget {
  const MetaLine({super.key, required this.parts, this.color});

  final List<String> parts;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = TapText.sans(11.1429, height: 16.7143, color: color ?? c.mutedFg);
    final gap = 6 * k;
    final dot = 3 * k;
    final scaler = MediaQuery.textScalerOf(context);
    return SizedBox(
      height: 12 * 13 / 14 * 1.45,
      child: LayoutBuilder(
        builder: (context, box) {
          final shown = metaParts(parts, box.maxWidth, gap * 2 + dot, (text) => _widthOf(text, style, scaler));
          return ClipRect(
            child: OverflowBox(
              alignment: Alignment.centerLeft,
              maxWidth: double.infinity,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: gap,
                children: [
                  for (final (index, part) in shown.indexed) ...[
                    if (index > 0)
                      Opacity(
                        opacity: 0.55,
                        child: Container(
                          width: dot,
                          height: dot,
                          decoration: BoxDecoration(color: style.color, shape: BoxShape.circle),
                        ),
                      ),
                    Text(part, maxLines: 1, softWrap: false, style: style),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  static double _widthOf(String text, TextStyle style, TextScaler scaler) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }
}

/// 一行放得下時各段照原樣；放不下時最後一段先截短（`text-overflow: ellipsis`），至少留第一個字加「…」；還是放不下時，
/// 從倒數第二段往前各自截短（每段同樣至少留第一個字加「…」）。[between] 是兩段之間的圓點加兩邊的間隔，[widthOf] 量字寬。
List<String> metaParts(List<String> parts, double width, double between, double Function(String text) widthOf) {
  if (parts.isEmpty || !width.isFinite) return parts;
  final widths = [for (final part in parts) widthOf(part)];
  var total = widths.fold<double>(0, (sum, value) => sum + value) + between * (parts.length - 1);
  if (total <= width + 0.01) return parts;
  // 每一段最少要的寬：第一個字加「…」（本來就比這短的照原寬）。
  double least(String part, double full) {
    final chars = part.characters;
    if (chars.length <= 1) return full;
    return math.min(full, widthOf('${chars.first}…'));
  }

  final shown = [...parts];
  for (var index = parts.length - 1; index >= 0 && total > width + 0.01; index--) {
    final keep = math.max(least(parts[index], widths[index]), widths[index] - (total - width));
    shown[index] = ellipsize(parts[index], keep, widthOf);
    total -= widths[index] - widthOf(shown[index]);
  }
  return shown;
}

/// 照瀏覽器的 `text-overflow: ellipsis` 截成 [width] 放得下的樣子：留最長的開頭加「…」；連一個字加「…」都放不下時留第一個
/// 字加「…」（由外層裁掉放不下的部分）。Flutter 的 ellipsis 在這時什麼都不畫。
String ellipsize(String text, double width, double Function(String text) widthOf) {
  if (widthOf(text) <= width + 0.01) return text;
  final chars = text.characters.toList();
  for (var keep = chars.length - 1; keep > 1; keep--) {
    final cut = '${chars.take(keep).join()}…';
    if (widthOf(cut) <= width + 0.01) return cut;
  }
  return chars.isEmpty ? text : '${chars.first}…';
}

/// 一頁裡的資料（`dl.cred-facts`）：左欄灰色的名稱，右欄值，13.5×縮放；列與列隔 8、欄與欄隔 16。
class CredFacts extends StatelessWidget {
  const CredFacts({super.key, required this.rows});

  /// 名稱與值（值是字串或一段 Widget）。
  final List<(String, Object)> rows;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = TapText.sans(12.5357, height: 18.8036, color: c.fg);
    return DefaultTextStyle.merge(
      style: style,
      child: Table(
        columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth()},
        defaultVerticalAlignment: TableCellVerticalAlignment.top,
        children: [
          for (final (index, (name, value)) in rows.indexed)
            TableRow(
              children: [
                Padding(
                  padding: EdgeInsets.only(right: 16 * k, top: index == 0 ? 0 : 8 * k),
                  child: Text(name, style: style.copyWith(color: c.mutedFg)),
                ),
                Padding(
                  padding: EdgeInsets.only(top: index == 0 ? 0 : 8 * k),
                  child: value is Widget ? value : Text('$value', style: style),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

/// 一頁的內容（`.cred-sheet`）：上面留 16，裡面的東西隔 18。
class CredSheet extends StatelessWidget {
  const CredSheet({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.only(top: 16 * k),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 18 * k, children: children),
    );
  }
}

/// 說明（`.cred-lead`）：13.5×縮放、行高 1.65、--fg-2。
class CredLead extends StatelessWidget {
  const CredLead(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Text(text, style: TapText.sans(12.5357, height: 20.6839, color: c.fg2));
  }
}

/// 名稱表單（RenameForm）：名稱、改了才能按的「保存」。
class RenameForm extends StatefulWidget {
  const RenameForm({
    super.key,
    required this.label,
    required this.value,
    required this.limit,
    required this.busy,
    required this.onSave,
  });

  final String label;
  final String value;
  final int limit;
  final bool busy;
  final ValueChanged<String> onSave;

  @override
  State<RenameForm> createState() => _RenameFormState();
}

class _RenameFormState extends State<RenameForm> {
  late final _name = TextEditingController(text: widget.value)..addListener(_onTextChanged);
  var _saving = false;
  var _saved = false;
  Timer? _savedTimer;

  void _onTextChanged() {
    if (_saved && _name.text.trim() != widget.value) {
      _saved = false;
      _savedTimer?.cancel();
    }
    setState(() {});
  }

  @override
  void didUpdateWidget(RenameForm old) {
    super.didUpdateWidget(old);
    // 存好了（名稱換了）：欄位照新的名稱，並短暫顯示 2 秒「已保存」微反饋。
    if (old.value != widget.value) {
      _name.text = widget.value;
      if (_saving) {
        _saving = false;
        _saved = true;
        _savedTimer?.cancel();
        _savedTimer = Timer(const Duration(seconds: 2), () {
          if (mounted) setState(() => _saved = false);
        });
      }
    } else if (old.busy && !widget.busy && _saving) {
      _saving = false;
    }
  }

  @override
  void dispose() {
    _savedTimer?.cancel();
    _name.removeListener(_onTextChanged);
    _name.dispose();
    super.dispose();
  }

  bool get _ready => _name.text.trim().isNotEmpty && _name.text.trim() != widget.value;

  void _save() {
    if (!_ready || widget.busy) return;
    _saving = true;
    _saved = false;
    _savedTimer?.cancel();
    widget.onSave(_name.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [
        LabeledField(label: widget.label, controller: _name, maxLength: widget.limit, onSubmitted: (_) => _save()),
        Row(
          spacing: 10 * k,
          children: [
            TapButton(label: '保存', primary: true, onPressed: widget.busy || !_ready ? null : _save),
            if (_saved)
              Semantics(
                liveRegion: true,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4 * k,
                  children: [
                    TapIconView(TapIcon.check, size: 13.5 * k, stroke: 2, color: c.success),
                    Text(
                      '已保存',
                      style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.success),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// 危險動作（DangerAction）：放在頁面最下面、跟上面隔一條線；第一下展開說明與確認鍵（出現後 0.6 秒內按不下去），
/// 確認了才做。
class DangerAction extends StatefulWidget {
  const DangerAction({
    super.key,
    required this.label,
    required this.confirm,
    required this.busy,
    this.error,
    required this.onConfirm,
  });

  final String label;
  final String confirm;
  final bool busy;
  final String? error;
  final VoidCallback onConfirm;

  @override
  State<DangerAction> createState() => DangerActionState();
}

class DangerActionState extends State<DangerAction> {
  var _asking = false;
  final _box = GlobalKey();

  /// 由同頁其他提示條直接展開這份確認框，走同一套確認與安全延遲流程。
  void openConfirm() => _ask();

  void closeConfirm() {
    if (_asking && mounted) setState(() => _asking = false);
  }

  /// 展開確認：確認框位在頁面最下方，可能落在可視區外，自動捲動至可見位置。
  void _ask() {
    setState(() => _asking = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final box = _box.currentContext;
      if (box == null || !box.mounted) return;
      Scrollable.ensureVisible(
        box,
        duration: TapMotion.normal,
        curve: tapEase,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final error = widget.error;
    return Container(
      margin: EdgeInsets.only(top: 6 * k),
      padding: EdgeInsets.only(top: 18 * k),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: c.border, width: k),
        ),
      ),
      child: _asking
          ? Container(
              key: _box,
              padding: EdgeInsets.symmetric(vertical: 12 * k, horizontal: 14 * k),
              decoration: BoxDecoration(
                color: mix(c.destructive, 0.05, c.bg),
                border: Border.all(color: mix(c.destructive, 0.35, c.border), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 10 * k,
                children: [
                  Text(widget.confirm, style: TapText.sans(12.5357, height: 20.0571, color: c.fg)),
                  if (error != null) FormError(error),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 8 * k,
                    children: [
                      TapButton(label: '取消', onPressed: widget.busy ? null : () => setState(() => _asking = false)),
                      ArmedDangerButton(label: widget.label, onPressed: widget.busy ? null : widget.onConfirm),
                    ],
                  ),
                ],
              ),
            )
          : TapButton(label: widget.label, quietDanger: true, block: true, onPressed: _ask),
    );
  }
}

/// 實心紅的確認鍵（`.button.is-danger` 加 ArmedButton）：出現後 0.6 秒內按了不算（連點兩下不會直接做）。
class ArmedDangerButton extends StatefulWidget {
  const ArmedDangerButton({super.key, required this.label, required this.onPressed, this.icon});

  final String label;
  final TapIcon? icon;
  final VoidCallback? onPressed;

  @override
  State<ArmedDangerButton> createState() => _ArmedDangerButtonState();
}

class _ArmedDangerButtonState extends State<ArmedDangerButton> {
  var _armed = false;
  var _down = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armed = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final enabled = widget.onPressed != null;
    final live = enabled && _armed;
    final fill = _down ? mix(c.destructiveFill, 0.86, c.bg) : c.destructiveFill;
    return FocusTap(
      onTap: widget.onPressed,
      enabled: live,
      radius: TapSizes.radiusSm * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        excludeSemantics: true,
        onTap: live ? widget.onPressed : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: live ? (_) => setState(() => _down = true) : null,
          onTapUp: (_) => setState(() => _down = false),
          onTapCancel: () => setState(() => _down = false),
          onTap: live ? widget.onPressed : null,
          child: Opacity(
            opacity: enabled ? (_armed ? 1 : 0.7) : 0.5,
            // 主題的掛勾樣式（`.button.is-danger`）。
            child: PartButton(
              variants: const {'danger-fill'},
              disabled: !live,
              active: _down,
              box: BoxDecoration(color: fill, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
              foreground: const Color(0xffffffff),
              scale: k,
              builder: (context, decoration, part, ink) => Container(
                height: hitOf(context),
                padding: EdgeInsets.symmetric(horizontal: 12 * k),
                decoration: decoration,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 7 * k,
                  children: [
                    if (widget.icon != null) TapIconView(widget.icon!, size: 15 * k, color: ink),
                    Text(
                      PartText.text(part, TapType.buttonCase.apply(widget.label)),
                      style: PartText.style(
                        part,
                        TapText.sans(
                          12.5357,
                          height: 18.8036,
                          weight: TapType.button,
                          letterSpacing: noSpacing,
                          color: ink,
                        ),
                      ),
                    ),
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

/// 灰色的一行說明（`.cred-empty`）：读取失败、不支持、已删除這類狀態。讀取中用 [SettingsLoading]，空清單用 [SettingsEmptyState]。
class SettingsEmpty extends StatelessWidget {
  const SettingsEmpty(this.text, {super.key, this.inCard = true});

  final String text;
  final bool inCard;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: inCard ? EdgeInsets.symmetric(vertical: 14 * k, horizontal: setX * k) : EdgeInsets.zero,
      child: Text(text, style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
    );
  }
}
