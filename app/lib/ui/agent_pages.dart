// 目錄式的設定頁共用的零件（設定的各頁、設定 → Agent、「管理会话」、項目動作）。對應 web/src/SettingsParts.tsx 的 Section、
// SettingRow、SwitchRow 與 web/src/AgentPages.tsx 的 Entry、SaveStatus、DocGate、Field、AutoText（只做用到的）；樣式照
// styles.css 的「小分類」與 agents.css 的「總覽」「小頁面」。數字照網頁端手機版量的（app/tool/spec/pages.mjs 的 manage、
// actions 情境，measure.mjs 的 settings 情境）：字級照觸控的介面大小（`--u` 是 13/14）寫，網頁端寫死的 CSS 像素乘 [cssPx]。
// 設定頁（lib/pages/settings/parts.dart）轉出這裡的小分類、卡片與列，不另寫一份。
import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../state/auto_save.dart';
import '../state/config_doc.dart';
import '../theme/color_mix.dart' show MixSpace;
import '../theme/theme.dart';
import 'controls.dart';
import 'cursor_blink.dart';
import 'form.dart' show cssPx, TapSwitch;
import 'icon.dart';
import 'key_focus.dart';
import 'menu_focus.dart' show FocusRing;
import 'metric_cards.dart' show MetricPill, MetricTone;
import 'page_sheet.dart';
import 'press_fill.dart';
import 'secret_eye.dart';
import 'sheet.dart';
import 'status_slot.dart';
import 'tap_select.dart' show TapFieldFrame, tapSelectHeight;
import 'theme_part.dart';
import '../platform/text_input.dart';
import 'ui_scale.dart';

/// 卡片內左右的留白（`--set-x`）。
const setX = 14.0;

/// 推進目錄式頁面的下一層（網頁端同一個 Sheet 換內容、`back` 寫上一層的名稱）：手機上是另一頁，左上角返回寫著
/// [back]、右上角「关闭」收起整疊（[onClose]）；電腦上疊一個置中的對話框。
Future<T?> showLevel<T>(
  BuildContext context, {
  required String title,
  required String back,
  required VoidCallback onClose,
  bool wide = true,
  required WidgetBuilder builder,
}) {
  if (UiScale.mobileOf(context)) {
    return showPageSheet<T>(context, title: title, back: back, onClose: onClose, builder: builder);
  }
  return showSheet<T>(context, title: title, wide: wide, builder: builder);
}

/// 目錄式頁面的內容（`.sheet-body`：左右 20、底下 20，加上系統的 Home 指示條）：可以捲。
class DocScroll extends StatelessWidget {
  const DocScroll({super.key, required this.children, this.top = 0});

  final List<Widget> children;

  /// 第一個區塊的上外距（小頁面 `.doc-page` 是 14、小分類是 18、總覽的頭是 12）。
  final double top;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final bottom = UiScale.mobileOf(context)
        ? math.max(MediaQuery.paddingOf(context).bottom, MediaQuery.viewInsetsOf(context).bottom)
        : 0.0;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20 * k, top * k, 20 * k, 20 * k + bottom),
      child: DefaultTextStyle.merge(
        style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
      ),
    );
  }
}

/// 小標題（`.settings-title`）：12×縮放、500、灰；左右比卡片多 1，對齊卡片框線內的字。
TextStyle settingsTitleStyle(TapColors c) =>
    TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg);

/// 卡片下方的說明（`.settings-note`）：12×縮放、行高 1.55、灰。
TextStyle settingsNoteStyle(TapColors c) => TapText.sans(11.1429, height: 17.2714, color: c.mutedFg);

/// 說明（`.settings-note`）：左右比卡片多 1，對齊卡片框線內的字。[text] 是一段字或幾段（夾著等寬字的路徑）。
class DocNote extends StatelessWidget {
  const DocNote(this.text, {super.key, this.spans});

  final String text;
  final List<InlineSpan>? spans;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = settingsNoteStyle(c);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k),
      child: spans == null ? Text(text, style: style) : Text.rich(TextSpan(children: spans), style: style),
    );
  }
}

/// 一個小分類（`.settings-section`）：可選的小標題，列放在同一張卡片裡，說明寫在卡片下方。[card] 是 false 時內容
/// 自己有外框（主題方塊、退出登錄這類），不再包一層卡片。[note] 可以是字串、[DocNote] 或一段 Widget（夾著程式碼、提醒色）。
class SettingsSection extends StatelessWidget {
  const SettingsSection({
    super.key,
    this.title,
    this.subtitle,
    this.icon,
    this.note,
    this.card = true,
    required this.children,
  });

  final String? title;

  /// 標題正下方、卡片正上方的開頭範圍說明（例如「仅影响当前设备」）。
  final String? subtitle;

  /// 標題左側精簡小圖示（Bento 分組標頭風格）。
  final TapIcon? icon;
  final Object? note;
  final bool card;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final note = this.note;
    // 主題的掛勾樣式（`[data-part="settings-title"]`）：小標題的字（字色、字體、字重、字距、大小寫）。
    final titlePart = title == null ? PartStyle.none : PartScope.resolve(context, [const PartNode('settings-title')]);
    final titleText = title == null
        ? null
        : Text(PartText.text(titlePart, title!), style: PartText.style(titlePart, settingsTitleStyle(c)));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (titleText != null)
          Padding(
            padding: EdgeInsets.fromLTRB(
              (setX + 1) * k,
              0,
              (setX + 1) * k,
              (subtitle != null && subtitle!.isNotEmpty ? 2 : 6) * k,
            ),
            child: Semantics(
              header: true,
              child: icon == null
                  ? titleText
                  : Row(
                      spacing: 5.5 * k,
                      children: [
                        TapIconView(icon!, size: 12.5 * k, color: c.mutedFg),
                        Flexible(child: titleText),
                      ],
                    ),
            ),
          ),
        if (subtitle != null && subtitle!.isNotEmpty)
          Padding(
            padding: EdgeInsets.fromLTRB((setX + 1) * k, 0, (setX + 1) * k, 7 * k),
            child: Text(subtitle!, style: TapText.sans(10.8, height: 15.8, color: c.mutedFg)),
          ),
        if (card) SettingsCard(children: children) else ...children,
        if (note != null)
          Padding(
            padding: EdgeInsets.only(top: 7 * k),
            child: switch (note) {
              final DocNote note => note,
              final Widget widget => Padding(
                padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k),
                child: DefaultTextStyle.merge(style: settingsNoteStyle(c), child: widget),
              ),
              _ => DocNote('$note'),
            },
          ),
      ],
    );
  }
}

/// 卡片裡的列與上一列之間的線從哪裡開始（預設是文字的左緣 [setX]）：分類列（圖示方塊、名稱）兩列相接時從圖示右邊開始。
abstract interface class DividerInset {
  double dividerLeft(BuildContext context);
}

/// 圓角卡片（`.settings-card`）：1 的框、圓角 12、頁面底色；列與列之間一條細線，從文字的左緣（14）開始，畫在下一列的
/// 上緣（`::before`，不佔高度）。兩列都是 [DividerInset] 時照它給的位置。
class SettingsCard extends StatelessWidget {
  const SettingsCard({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.of(context).colors;
    final k = cssPx(context);
    return CardFrame(
      clip: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, child) in children.indexed)
            if (index == 0)
              child
            else
              Stack(
                children: [
                  child,
                  Positioned(
                    left: child is DividerInset && children[index - 1] is DividerInset
                        ? (child as DividerInset).dividerLeft(context)
                        : setX * k,
                    right: 0,
                    top: 0,
                    child: IgnorePointer(
                      child: Container(height: k, color: c.border),
                    ),
                  ),
                ],
              ),
        ],
      ),
    );
  }
}

/// 讀取中的佔位（`.settings-skeleton`）：讀取超過 100 毫秒才畫出 [rows] 條等高（52）的靜態灰條（--muted），讀好時原地
/// 換成內容；100 毫秒內讀好的不閃灰條。灰條出現前先佔同樣的高度，出現時下面的內容不被推動，也不會由一行「正在读取…」
/// 突然撐成整張卡片。不做掃光，減少動態效果時也一樣。讀屏念「正在读取…」。[inCard]：放在別人的卡片裡（只畫列與接缝），
/// 否則自己帶卡片。
class SettingsLoading extends StatefulWidget {
  const SettingsLoading({super.key, this.rows = 3, this.inCard = false});

  final int rows;
  final bool inCard;

  /// 灰條出現前等多久。
  static const delay = Duration(milliseconds: 100);

  @override
  State<SettingsLoading> createState() => _SettingsLoadingState();
}

class _SettingsLoadingState extends State<SettingsLoading> {
  Timer? _timer;
  var _shown = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer(SettingsLoading.delay, () {
      if (mounted) setState(() => _shown = true);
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
    Widget bar(double tall) => Container(
      height: tall,
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(tall / 2)),
    );
    // 左邊標題那條的長短輪流換，看起來是一列一列的設定，不是一整塊；右邊一小條是值或開關的位置。
    const widths = [0.38, 0.26, 0.32];
    final rows = [
      for (var i = 0; i < widget.rows; i++)
        SizedBox(
          height: 52 * k,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: setX * k),
            child: Row(
              spacing: 16 * k,
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(widthFactor: widths[i % widths.length], child: bar(10 * k)),
                  ),
                ),
                SizedBox(width: 36 * k, child: bar(10 * k)),
              ],
            ),
          ),
        ),
    ];
    final body = widget.inCard
        ? Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, row) in rows.indexed)
                if (index == 0)
                  row
                else
                  Stack(
                    children: [
                      row,
                      Positioned(
                        left: setX * k,
                        right: 0,
                        top: 0,
                        child: Container(height: k, color: c.border),
                      ),
                    ],
                  ),
            ],
          )
        : SettingsCard(children: rows);
    // 出現前照樣排版、只是不畫，前後一樣高。
    return Semantics(
      container: true,
      label: '正在读取…',
      child: ExcludeSemantics(
        child: Visibility(
          visible: _shown,
          maintainSize: true,
          maintainAnimation: true,
          maintainState: true,
          child: body,
        ),
      ),
    );
  }
}

/// 空清單（`.settings-empty-state`）：柔和的內框（--muted 40% 的底、圓角 8、上下 16）、16 的弱化圖示、書面的主說明，
/// 可再接一行操作指引（[hint]）。[inCard] 是 true 時放在設定卡片裡，四周留 10；是 false 時直接放（外面已有內距，或不在
/// 卡片裡）。讀取中用 [SettingsLoading]；讀取失敗、不支援這類一行說明仍用 [SettingsEmpty]。
class SettingsEmptyState extends StatelessWidget {
  const SettingsEmptyState(this.title, {super.key, this.hint, this.icon = TapIcon.circleDashed, this.inCard = true});

  final String title;
  final String? hint;
  final TapIcon icon;
  final bool inCard;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final frame = MergeSemantics(
      child: Container(
        padding: EdgeInsets.symmetric(vertical: 16 * k, horizontal: 14 * k),
        decoration: BoxDecoration(
          color: c.muted.withValues(alpha: c.muted.a * 0.4),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10 * k,
          children: [
            // 圖示對齊第一行字的中間（行高 18、圖示 16）。
            Padding(
              padding: EdgeInsets.only(top: k),
              child: TapIconView(icon, size: 16 * k, color: c.mutedFg),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2 * k,
                children: [
                  Text(
                    title,
                    style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg),
                  ),
                  if (hint != null) Text(hint!, style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return inCard ? Padding(padding: EdgeInsets.all(10 * k), child: frame) : frame;
  }
}

/// 設定頁的卡片的外框（掛勾 card：`.settings-card`、`.agent-paths`，設定的各頁、管理会话、定時任務、派給新会话、交叉審查的
/// 卡片與 CLI 程式路徑）：1 的框、圓角 12（--radius-lg）、頁面底色（--bg），陰影照主題（`box-shadow: var(--card-shadow)`，官方是
/// none）。主題的 theme.css 寫了 card 時照它換掉底、框、圓角、陰影（「视差滚动」的淡玻璃：深色透一點白、淺色是半透明的白，
/// 陰影只畫在框外，半透明的底下面不透出陰影）；官方的「默认」與沒寫到的主題照原本的畫法。[clip]：裡面照外框的內圓角裁切
/// （列按著時的底不超出圓角，網頁端的 overflow: hidden）。
class CardFrame extends StatelessWidget {
  const CardFrame({super.key, this.padding, this.clip = false, required this.child});

  final EdgeInsetsGeometry? padding;
  final bool clip;
  final Widget child;

  @override
  Widget build(BuildContext context) => ThemePart(
    part: 'card',
    builder: (context, part) {
      final theme = TapTheme.of(context);
      final c = theme.colors;
      final k = cssPx(context);
      final radius = BorderRadius.circular(TapSizes.radiusLg * k);
      final border = Border.all(color: c.border, width: k);
      Decoration decoration;
      var outer = radius;
      var width = k;
      if (part.isEmpty) {
        decoration = BoxDecoration(
          color: c.panelBg,
          border: border,
          borderRadius: radius,
        ).shadowed(theme.shadows.cardShadow, theme.shadows.cardInset, scale: k);
      } else {
        final outerShadows = scaledShadows(theme.shadows.cardShadow, k);
        final surface = PartSurface(
          part,
          color: c.panelBg,
          border: border,
          radius: radius,
          shadows: outerShadows.isEmpty ? null : outerShadows,
          inset: scaledShadows(theme.shadows.cardInset, k),
          current: c.fg,
          scale: k,
        );
        decoration = surface.decoration(context);
        outer = surface.radius ?? BorderRadius.zero;
        width = surface.border?.top.width ?? 0;
      }
      return Container(
        padding: padding,
        decoration: decoration,
        child: clip
            ? ClipRRect(
                borderRadius: BorderRadius.only(
                  topLeft: Radius.circular(innerRadius(outer.topLeft.x, width)),
                  topRight: Radius.circular(innerRadius(outer.topRight.x, width)),
                  bottomLeft: Radius.circular(innerRadius(outer.bottomLeft.x, width)),
                  bottomRight: Radius.circular(innerRadius(outer.bottomRight.x, width)),
                ),
                child: child,
              )
            : child,
      );
    },
  );
}

/// 一塊小頁面的卡片（`.doc-card`）：1 的框、圓角 12、Bento surface 底色、留白 14、裡面的欄位間隔 16。
class DocCard extends StatelessWidget {
  const DocCard({super.key, required this.children, this.gap = 16});

  final List<Widget> children;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.all(setX * k),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ).shadowed(theme.shadows.cardShadow, theme.shadows.cardInset, scale: k),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: gap * k, children: children),
    );
  }
}

/// 按著時底色換成 --muted（`.settings-card > button.setting-row:active`）；滑鼠移上去也是。[enabled] 是 false 時按不下。
class DocPressable extends StatefulWidget {
  const DocPressable({super.key, required this.onTap, required this.child, this.enabled = true, this.fill = true});

  final VoidCallback? onTap;
  final Widget child;
  final bool enabled;

  /// 滑過、按著時鋪 --muted 的底（網頁端 `button.setting-row`）；開關列是 `label.setting-row`，沒有這層底，給 false。
  final bool fill;

  @override
  State<DocPressable> createState() => _DocPressableState();
}

class _DocPressableState extends State<DocPressable> {
  var _down = false;
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.enabled && widget.onTap != null;
    // 鍵盤焦點（ui/key_focus.dart）：能點的整列（`button.setting-row`）外框畫在裡面（outline-offset: -2px）；開關列網頁端
    // 是 `label` 包著 `input[role=switch]`，焦點在開關上，外框畫在開關外面（[SwitchFocus]）。
    return FocusTap.builder(
      onTap: enabled
          ? () {
              AutoText.flush();
              widget.onTap!();
            }
          : null,
      onPress: (down) => setState(() => _down = down),
      builder: (context, focused) => widget.fill
          ? FocusRing(on: focused, unit: cssPx(context), offset: -2, child: _row(c, enabled))
          : SwitchFocus(on: focused, child: _row(c, enabled)),
    );
  }

  Widget _row(TapColors c, bool enabled) {
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapCancel: () => setState(() => _down = false),
        onTapUp: (_) => setState(() => _down = false),
        onTap: enabled
            ? () {
                AutoText.flush();
                widget.onTap!();
              }
            : null,
        child: AnimatedContainer(
          duration: TapMotion.fast,
          color: widget.fill && enabled && (_down || _hover) ? c.muted : c.muted.withValues(alpha: 0),
          child: widget.child,
        ),
      ),
    );
  }
}

/// 總覽的一列（`.setting-row.agent-entry`）：左邊名稱，右邊現在的值（靠右、最多兩行），能點的最右邊一個箭頭（點了進那
/// 一頁）；沒有 [onTap] 的只是寫著。卡片（`.settings-card`）裡的列上下 8、左右 14，至少 48×縮放高；[inset] 是 false 時是
/// `.doc-card` 裡的列（上下 10、左右不留、至少 56 高，列與列之間沒有線）。
class Entry extends StatelessWidget {
  const Entry({
    super.key,
    required this.label,
    required this.value,
    this.onTap,
    this.icon,
    this.pill,
    this.mono = false,
    this.warn = false,
    this.inset = true,
    this.anywhere = false,
  });

  final String label;
  final String value;
  final VoidCallback? onTap;

  /// 名稱左側的精簡小圖示（可選）。
  final TapIcon? icon;

  /// 右側數值使用微膠囊呈現時的語意色調（可選）。
  final MetricTone? pill;
  final bool mono;
  final bool warn;
  final bool inset;

  /// 放不下時照網頁端的 `overflow-wrap: anywhere` 斷行（見 [breakAnywhere]：先在「、」、空白這類地方換行，一個詞放不下
  /// 才從中間斷，不在「/」後面斷）。
  final bool anywhere;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = warn ? c.warning : c.mutedFg;
    final left = icon == null
        ? Text(label, style: TapText.sans(13, height: 19.5, color: c.fg))
        : Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 8 * k,
            children: [
              TapIconView(icon!, size: 14.5 * k, color: c.mutedFg),
              Text(label, style: TapText.sans(13, height: 19.5, color: c.fg)),
            ],
          );
    final right = pill != null
        ? Align(
            alignment: Alignment.centerRight,
            child: MetricPill(text: value, tone: warn ? MetricTone.warning : pill!, mono: mono, compact: true),
          )
        : Text(
            anywhere ? breakAnywhere(value) : value,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.right,
            style: mono
                ? TapText.mono(11.1429, height: 16.1571, color: color)
                : TapText.sans(12.0714, height: 17.5036, color: color),
          );
    final row = Container(
      constraints: BoxConstraints(minHeight: inset ? 48 * 13 / 14 : 56 * k),
      padding: inset
          ? EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k)
          : EdgeInsets.symmetric(vertical: 10 * k),
      child: Row(
        spacing: 12 * k,
        children: [
          left,
          Expanded(child: right),
          if (onTap != null)
            // 箭頭的筆畫右緣落在列的內距上（`margin-right: -6px`：只佔 10 寬，畫 16）。
            SizedBox(
              width: 10 * k,
              height: 16 * k,
              child: OverflowBox(
                maxWidth: 16 * k,
                alignment: Alignment.centerLeft,
                child: Opacity(
                  opacity: 0.7,
                  child: TapIconView(TapIcon.chevronRight, size: 16 * k, color: c.mutedFg),
                ),
              ),
            ),
        ],
      ),
    );
    if (onTap == null) return Semantics(container: true, label: '$label\n$value', excludeSemantics: true, child: row);
    return Semantics(
      container: true,
      button: true,
      label: label,
      value: value,
      onTap: onTap,
      excludeSemantics: true,
      child: DocPressable(onTap: onTap, child: row),
    );
  }
}

/// 照瀏覽器的 `overflow-wrap: anywhere` 斷行：先在一般的斷點換行（空白、「、」這類標點後面），一個詞整列都放不下時才從
/// 中間斷。Flutter 排字時放不下的詞本來就從中間斷，這裡只補兩邊斷點不一樣的地方：Flutter（ICU）在詞裡的「/」後面可以
/// 斷，瀏覽器不斷（很長的路徑照網頁端從字的中間換行，不在「/」後面）。在「/」後面接一個 U+2060（不斷行、不佔寬），
/// 路徑整段當成一個詞。以前每個字之間都插零寬空白，放得下下一行的詞也被切開（管理会话的「….json、CLA」「UDE.md」）。
String breakAnywhere(String text) => text.replaceAllMapped(RegExp(r'/(?=[^\s/])'), (_) => '/\u2060');

/// 設定列（`.settings-card > .setting-row`）：左邊名稱（14×縮放、400）與說明（12×縮放、灰），右邊放控制項；列最少
/// 48×縮放高，上下 8、左右 14。[inCard] 是 false 時是卡片外的列（`.setting-row`：56 高、上下 10、名稱 13.5×縮放、500）。
class SettingRow extends StatelessWidget {
  const SettingRow({
    super.key,
    required this.title,
    this.note,
    this.noteColor,
    this.trailing,
    this.onTap,
    this.inCard = true,
    this.semantics,
    this.pressFill = true,
  });

  final String title;
  final String? note;

  /// 能點的整列滑過、按著時鋪底（[DocPressable.fill]）；開關列不鋪。
  final bool pressFill;

  /// 說明換成別的顏色（模型價格同步失敗時是危險紅，`small.is-error`）。
  final Color? noteColor;
  final Widget? trailing;

  /// 整列能點（開關列、字體列）。
  final VoidCallback? onTap;
  final bool inCard;

  /// 整列的無障礙說明（開關列給 toggled）；沒給時名稱與說明各自念。
  final SemanticsProperties? semantics;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final title = Text(
      this.title,
      style: inCard
          ? TapText.sans(13, height: 19.5, color: c.fg)
          : TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
    );
    final note = this.note;
    Widget row = Container(
      constraints: BoxConstraints(minHeight: inCard ? 48 * 13 / 14 : 56 * k),
      padding: inCard
          ? EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k)
          : EdgeInsets.symmetric(vertical: 10 * k),
      child: Row(
        spacing: 16 * k,
        children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                title,
                if (note != null && note.isNotEmpty)
                  Padding(
                    padding: EdgeInsets.only(top: 2 * k),
                    child: Text(note, style: TapText.sans(11.1429, height: 17.2714, color: noteColor ?? c.mutedFg)),
                  ),
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    );
    if (onTap != null) row = DocPressable(onTap: onTap!, fill: pressFill, child: row);
    final semantics = this.semantics;
    if (semantics != null) {
      row = Semantics.fromProperties(container: true, excludeSemantics: true, properties: semantics, child: row);
    }
    return row;
  }
}

/// 開關列（`SwitchRow`）：整列都能點，右邊是開關。
class SettingSwitch extends StatelessWidget {
  const SettingSwitch({super.key, required this.title, this.note, required this.value, required this.onChanged});

  final String title;
  final String? note;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final change = onChanged;
    return SettingRow(
      title: title,
      note: note,
      trailing: TapSwitch(on: value, enabled: change != null),
      onTap: change == null ? null : () => change(!value),
      // 網頁端的開關列是 `<label class="setting-row">`：整列點得到，滑過、按著不變底色（只有 `button.setting-row` 會）。
      pressFill: false,
      semantics: SemanticsProperties(
        label: title,
        hint: note,
        toggled: value,
        enabled: change != null,
        onTap: change == null ? null : () => change(!value),
      ),
    );
  }
}

/// 頂上一行的狀態（`.save-status`）：平常、正在保存（轉圈）、已保存（綠，可以撤銷）、存不進去（紅）。一直佔著這一行
/// （至少 22 高），存的時候下面的欄位不會跳動。
enum SaveState { idle, saving, ok, error }

class StatusLine extends StatelessWidget {
  const StatusLine({super.key, required this.state, required this.text, this.onUndo, this.onRetry, this.inset = true});

  final SaveState state;
  final String text;

  /// 已保存時的「撤销」；沒有就不放。
  final VoidCallback? onUndo;

  /// 存不進去時的「重试」；沒有就不放。
  final VoidCallback? onRetry;

  /// 左右照卡片裡的字縮進（`--set-x` 加 1）；false 時跟欄位的字對齊（通知渠道那一頁的 `.channel-form > .save-status`）。
  final bool inset;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    Color lab(Color a, double share, Color b) => mix(a, share, b, space: MixSpace.oklab);
    final (bg, color) = switch (state) {
      SaveState.ok => (lab(c.success, dark ? 0.18 : 0.11, c.surface), lab(c.success, dark ? 0.85 : 0.72, c.fg)),
      SaveState.error => (
        lab(c.destructive, dark ? 0.18 : 0.11, c.surface),
        lab(c.destructive, dark ? 0.85 : 0.78, c.fg),
      ),
      SaveState.saving => (lab(c.brand, dark ? 0.16 : 0.10, c.surface), lab(c.brand, dark ? 0.85 : 0.80, c.fg)),
      SaveState.idle => (c.muted, c.mutedFg),
    };
    final style = TapText.sans(11.1429, height: 16.0, weight: FontWeight.w500, color: color);
    final icon = switch (state) {
      SaveState.saving => Spinner(size: 12 * k, color: color),
      SaveState.ok => TapIconView(TapIcon.circleCheck, size: 12.5 * k, color: color),
      SaveState.error => TapIconView(TapIcon.circleAlert, size: 12.5 * k, color: color),
      SaveState.idle => Container(
        width: 5 * k,
        height: 5 * k,
        decoration: BoxDecoration(color: c.mutedFg.withValues(alpha: 0.65), shape: BoxShape.circle),
      ),
    };
    return Semantics(
      liveRegion: state != SaveState.idle,
      child: Container(
        constraints: BoxConstraints(minHeight: 24 * k),
        padding: EdgeInsets.symmetric(horizontal: inset ? (setX + 1) * k : 0),
        alignment: Alignment.centerLeft,
        // 間距用各項的左內距，不用 Wrap 的 spacing：Wrap 量自己的寬度時不算 spacing，照內容寬擺放（設定頁頭）時會少 8 而換行。
        child: Wrap(
          runSpacing: 4 * k,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Container(
              padding: EdgeInsets.symmetric(horizontal: 8.5 * k, vertical: 3 * k),
              decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5.5 * k,
                children: [
                  icon,
                  Flexible(child: Text(text, style: style)),
                ],
              ),
            ),
            if (onUndo != null)
              Padding(
                padding: EdgeInsets.only(left: 8 * k),
                child: _UndoButton(onTap: onUndo!),
              ),
            if (onRetry != null)
              Padding(
                padding: EdgeInsets.only(left: 8 * k),
                child: _UndoButton(onTap: onRetry!, label: '重试', icon: TapIcon.refreshCw),
              ),
          ],
        ),
      ),
    );
  }
}

/// 「撤销」（`.save-status .text-button`）：品牌色、跟這一行一樣大的字，前面 13 的 Undo2；按著時品牌色薄染的底
/// （`.text-button:active`）。
class _UndoButton extends StatelessWidget {
  const _UndoButton({required this.onTap, this.label = '撤销', this.icon = TapIcon.undo2});

  final VoidCallback onTap;
  final String label;
  final TapIcon icon;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      container: true,
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: PressFill(
        onTap: onTap,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 4 * k,
          children: [
            TapIconView(icon, size: 13 * k, color: c.brand),
            Text(
              label,
              style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.brand),
            ),
          ],
        ),
      ),
    );
  }
}

/// 改了就存的檔案頂上那一行（AgentPages.tsx 的 SaveStatus）：平常寫「更改自动保存至 settings.json」，存的時候寫正在保存、
/// 已保存（6 秒內，可以撤銷）、存不進去的原因。設定裡推進去的小頁面有吸頂的頁頭（[StatusSlot]）時交給頁頭畫，
/// 這裡不佔位置；[gap] 是排在內容裡時與下面隔多少。
class SaveStatus extends StatefulWidget {
  const SaveStatus({super.key, required this.doc, this.file, this.gap = 0, this.inSlot = false});

  /// 設定檔或其他改了就存的東西（多組配置的編輯頁）。
  final AutoSave doc;

  /// 存到哪個檔（寫成「更改自动保存至 …」）；不是檔案的（存在 Tap-Code 自己那裡）寫「更改自动保存」。
  final String? file;
  final double gap;

  /// 已經畫在頁頭裡的那一份（不再登記）。
  final bool inSlot;

  @override
  State<SaveStatus> createState() => _SaveStatusState();
}

class _SaveStatusState extends State<SaveStatus> {
  int? _shownFor;
  Timer? _timer;

  /// 這一次保存已超過 120ms（才換成「正在保存」）。
  var _savingLong = false;
  Timer? _savingTimer;
  StatusSlotController? _slot;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final slot = widget.inSlot ? null : StatusSlot.of(context);
    if (slot == _slot) return;
    _slot?.release(this);
    _slot = slot;
    _claim();
  }

  @override
  void didUpdateWidget(SaveStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.doc != widget.doc || oldWidget.file != widget.file) _claim();
  }

  void _claim() {
    final doc = widget.doc;
    final file = widget.file;
    _slot?.claim(StatusSlotEntry(this, (_) => SaveStatus(doc: doc, file: file, inSlot: true)));
  }

  @override
  void dispose() {
    _slot?.release(this);
    _timer?.cancel();
    _savingTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_slot != null) return const SizedBox.shrink();
    final line = _line();
    return widget.gap > 0
        ? Padding(
            padding: EdgeInsets.only(bottom: widget.gap),
            child: line,
          )
        : line;
  }

  Widget _line() => ListenableBuilder(
    listenable: widget.doc,
    builder: (context, _) {
      final doc = widget.doc;
      final file = widget.file;
      // 頁頭裡的那一份不照卡片縮進（電腦靠右對齊接縫，手機那一條自己留了內距）。
      final inset = !widget.inSlot;
      if (doc.saving) {
        if (_savingLong) {
          return StatusLine(state: SaveState.saving, text: file != null ? '正在保存至 $file…' : '正在保存…', inset: inset);
        }
        // 120ms 內存好的不換成「正在保存」，那一行照原來的寫（存得快時不閃）。
        _savingTimer ??= Timer(const Duration(milliseconds: 120), () {
          _savingTimer = null;
          if (mounted) setState(() => _savingLong = true);
        });
      } else {
        _savingLong = false;
        _savingTimer?.cancel();
        _savingTimer = null;
      }
      if (doc.error != null) {
        return StatusLine(
          state: SaveState.error,
          text: doc.error!,
          onRetry: doc.canRetry ? () => unawaited(doc.retry()) : null,
          inset: inset,
        );
      }
      final saved = doc.savedAt;
      if (saved != null && DateTime.now().millisecondsSinceEpoch - saved < 6000) {
        // 6 秒後換回平常那一行。
        if (_shownFor != saved) {
          _shownFor = saved;
          _timer?.cancel();
          _timer = Timer(const Duration(milliseconds: 6000), () {
            if (mounted) setState(() {});
          });
        }
        return StatusLine(
          state: SaveState.ok,
          text: file != null ? '已保存至 $file' : '已保存',
          onUndo: doc.canUndo ? doc.undo : null,
          inset: inset,
        );
      }
      return StatusLine(state: SaveState.idle, text: file != null ? '更改自动保存至 $file' : '更改自动保存', inset: inset);
    },
  );
}

/// 讀取中（`.agent-loading`）：轉圈與一行灰字（13×縮放）。
class DocLoading extends StatelessWidget {
  const DocLoading(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Row(
      spacing: 8 * k,
      children: [
        Spinner(size: 14 * k, color: c.mutedFg),
        Flexible(
          child: Text(text, style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
        ),
      ],
    );
  }
}

/// 設定檔讀不懂（`.native-broken`）：警告色、前面 14 的 CircleAlert。
class DocBroken extends StatelessWidget {
  const DocBroken(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      liveRegion: true,
      child: Padding(
        padding: EdgeInsets.only(bottom: 10 * k),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 1.7 * k),
              child: TapIconView(TapIcon.circleAlert, size: 14 * k, color: c.warning),
            ),
            Expanded(
              child: Text(text, style: TapText.sans(11.6071, height: 17.4107, color: c.warning)),
            ),
          ],
        ),
      ),
    );
  }
}

/// 讀不到、讀不懂時寫明原因；不然畫出內容（AgentPages.tsx 的 DocGate）。[json] 是 true 時讀不懂的 JSON 也算。
class DocGate extends StatelessWidget {
  const DocGate({super.key, required this.doc, this.json = false, required this.builder});

  final ConfigDoc doc;
  final bool json;
  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: doc,
    builder: (context, _) {
      if (doc.loading) return const SettingsLoading();
      if (doc.loadError != null) return FormError(doc.loadError!);
      if (json && doc.json == null) return DocBroken('${doc.file?.path} 格式有误，请在「原文」中修正');
      return builder(context);
    },
  );
}

/// 一個欄位（`.profile-field`，手機上是上下排）：上面名稱（13×縮放、--fg-2），底下輸入，再下面小字（等寬、灰）。
class Field extends StatelessWidget {
  const Field({super.key, required this.label, this.hint, required this.child});

  final String label;
  final String? hint;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        ExcludeSemantics(
          child: Text(label, style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
        ),
        child,
        if (hint != null) Text(hint!, style: TapText.mono(10.2143, height: 15.3214, color: c.mutedFg)),
      ],
    );
  }
}

/// 打字的欄位（AgentPages.tsx 的 AutoText，`.profile-input input`）：離開輸入框或按回車才存（打到一半不存），Esc 改回去；
/// 檔案在別處改了就跟著換。36 高、左右 10、1 的框、圓角 8，字是 14×縮放；聚焦時框變品牌色、外面一圈淡的光暈。
class AutoText extends StatefulWidget {
  const AutoText({
    super.key,
    required this.label,
    required this.value,
    required this.onCommit,
    this.placeholder,
    this.mono = true,
    this.maxLength,
    this.onChanged,
    this.secret = false,
  });

  final String label;
  final String value;
  final String? placeholder;

  /// 金鑰：預設遮起來，右側的眼睛點擊才露出原文。
  final bool secret;

  /// 設定值用等寬字；名稱這類一般的字不用。
  final bool mono;
  final int? maxLength;
  final ValueChanged<String> onCommit;
  final ValueChanged<String>? onChanged;

  /// 正在打字的那一欄先交出去（按鈕、圖示在處理點按之前呼叫：iPhone 上點按鈕不會讓輸入框失焦）。
  static void flush() => _AutoTextState._active?._commit();

  @override
  State<AutoText> createState() => _AutoTextState();
}

class _AutoTextState extends State<AutoText> {
  late final _controller = SecretController(text: widget.value)..masked = widget.secret;
  final _focus = FocusNode();

  /// 金鑰欄位露出原文（[AutoText.secret]）。
  var _shown = false;

  /// 上一次交出去的字：存檔還沒回來（[AutoText.value] 還是舊的）時，失焦不再交一次。
  String? _sent;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_focusChanged);
  }

  @override
  void didUpdateWidget(AutoText old) {
    super.didUpdateWidget(old);
    if (old.value != widget.value) _sent = null;
    if (!_focus.hasFocus && widget.value != _controller.text) _controller.text = widget.value;
    _controller.masked = widget.secret && !_shown;
  }

  /// 打完字交出去（網頁端是離開輸入框時）：跟現在的值、上一次交出去的都一樣就不交。
  void _commit() {
    final text = _controller.text;
    if (text == widget.value || text == _sent) return;
    _sent = text;
    widget.onCommit(text.trim());
  }

  static _AutoTextState? _active;

  void _focusChanged() {
    if (_focus.hasFocus) {
      _active = this;
    } else {
      _commit();
      if (_active == this) _active = null;
    }
    setState(() {});
  }

  /// 金鑰欄位右側接眼睛；不是金鑰時原樣。
  Widget _withEye(double k, Widget field) {
    if (!widget.secret) return field;
    return Row(
      spacing: 6 * k,
      children: [
        Expanded(child: field),
        SecretEye(
          shown: _shown,
          onToggle: () => setState(() {
            _shown = !_shown;
            _controller.masked = !_shown;
          }),
        ),
      ],
    );
  }

  @override
  void dispose() {
    if (_active == this) _active = null;
    _focus.removeListener(_focusChanged);
    _focus.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = _focus.hasFocus;
    final style = widget.mono
        ? TapText.mono(13, height: 19.5, color: c.fg)
        : TapText.sans(13, height: 19.5, color: c.fg);
    return Semantics(
      label: widget.label,
      textField: true,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () {
            _controller.text = widget.value;
            _focus.unfocus();
          },
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _focus.requestFocus,
          child: TapFieldFrame(
            focused: focused,
            // 與下拉選單同高（電腦 34、觸控 40），字在框裡置中。用固定高而不是最小高：字的行高不跟著 k 縮放，電腦上
            // 內距加一行字會比 34 多出 1 點多，輸入框就比旁邊的選單高。
            height: tapSelectHeight(context),
            padding: EdgeInsets.symmetric(horizontal: 11 * k),
            child: Align(
              alignment: Alignment.centerLeft,
              child: _withEye(
                k,
                CupertinoTextField(
                  cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                  controller: _controller,
                  focusNode: _focus,
                  decoration: null,
                  padding: EdgeInsets.zero,
                  style: style,
                  placeholder: widget.placeholder,
                  // 等寬的欄位提示也是等寬字（網頁端只有 `.input-label` 裡的改回內文字）。
                  placeholderStyle: widget.mono
                      ? TapText.mono(13, height: 19.5, color: c.mutedFg)
                      : TapText.sans(13, height: 19.5, color: c.mutedFg),
                  cursorColor: c.brand,
                  autocorrect: false,
                  enableSuggestions: widget.secret ? false : platformEnableSuggestions(),
                  textCapitalization: TextCapitalization.none,
                  inputFormatters: [if (widget.maxLength != null) LengthLimitingTextInputFormatter(widget.maxLength)],
                  onSubmitted: (_) => _focus.unfocus(),
                  onChanged: widget.onChanged,
                  // 打完字直接點別的（另一個欄位、圖示、返回）：瀏覽器先讓輸入框失焦、存了再處理那一下；iPhone 上點按鈕不會讓
                  // 輸入框失焦，這裡在按下去的那一刻先交出去（鍵盤照樣開著）。
                  onTapOutside: (_) => _commit(),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
