// 表單的共用零件（新会话頁先用，之後的設定頁也用得到）。對應 web/src/styles.css 的 .field、.segmented、.segment、
// .choice-list、.choice、.inset-group、.switch-row 與 input[role=switch]、.disclosure、.command-preview、.form-note，
// 與新會話用的 .mode-tabs、.scope-chips、.chip、.history-agents（history.css）。
// 數字照網頁端量的（app/tool/spec/measure.mjs 的 nsess 情境，手機 402×874）：字級、行高照觸控的寫（電腦上整個畫面放大
// 14/13 之後剛好）；網頁端寫死的 CSS 像素（不乘 --u 的留白、圓角、高度）乘 [cssPx]，電腦上才不會跟著放大。
import 'package:flutter/widgets.dart';

import '../theme/color_mix.dart';
import '../theme/theme.dart';
import 'controls.dart' show TouchHitPad;
import 'key_focus.dart';
import 'menu_focus.dart' show FocusRing;
import 'theme_part.dart';
import 'ui_scale.dart';

/// 網頁端寫死的 CSS 像素換成這裡的數：觸控照原數；電腦上整個畫面放大了 14/13，要乘 [desktopPx] 才剛好。
double cssPx(BuildContext context) => UiScale.touchOf(context) ? 1 : desktopPx;

/// 點擊的大小（`--hit`）：觸控 34×縮放，滑鼠 32。
double hitOf(BuildContext context) => UiScale.touchOf(context) ? 34 * 13 / 14 : 32 * desktopPx;

/// 觸控端舒適點按熱區大小（40px）；滑鼠操作維持 32 CSS 像素。
double touchHitOf(BuildContext context) => UiScale.touchOf(context) ? 40.0 : 32 * desktopPx;

/// 清單一列的高（`--row`）：觸控 36×縮放，滑鼠 34。
double rowOf(BuildContext context) => UiScale.touchOf(context) ? 36 * 13 / 14 : 34 * desktopPx;

/// 一組欄位（`fieldset.field`）：上面一行小標（`legend`，12×縮放、灰），底下的內容間隔 8。
class FieldSet extends StatelessWidget {
  const FieldSet({super.key, required this.legend, required this.children});

  final String legend;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        Semantics(
          header: true,
          child: Text(
            legend,
            style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg),
          ),
        ),
        ...children,
      ],
    );
  }
}

/// 分段選擇（`.segmented` 的一格，`.segment`）：一行三格，選中的是品牌色的框（框外再一圈 1）與淡底。
class SegmentItem<T> {
  const SegmentItem({required this.value, required this.title, this.note, this.enabled = true});

  final T value;
  final String title;

  /// 底下一行小的等寬字（CLI 的 ID、「未找到」）；沒有就只有名稱。
  final String? note;

  /// 按不下（`.is-unavailable`：淡到 0.45）。
  final bool enabled;
}

class Segmented<T> extends StatelessWidget {
  const Segmented({super.key, required this.label, required this.items, required this.value, required this.onSelect});

  /// 這一組的名稱（無障礙）。
  final String label;
  final List<SegmentItem<T>> items;
  final T? value;
  final ValueChanged<T> onSelect;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    // 網頁端是三欄的格線（repeat(3, minmax(0, 1fr))）：不到三個時右邊空著，多了換行。
    final rows = <List<SegmentItem<T>>>[
      for (var i = 0; i < items.length; i += 3) items.sublist(i, i + 3 > items.length ? items.length : i + 3),
    ];
    final at = items.indexWhere((item) => item.value == value);
    return RadioKeys(
      count: items.length,
      selected: at,
      onSelect: (index) {
        if (items[index].enabled) onSelect(items[index].value);
      },
      child: Semantics(
        label: label,
        container: true,
        explicitChildNodes: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6 * k,
          children: [
            for (final row in rows)
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6 * k,
                  children: [
                    for (var i = 0; i < 3; i++)
                      Expanded(
                        child: i < row.length
                            ? _Segment(
                                item: row[i],
                                selected: row[i].value == value,
                                first: at < 0 && identical(row[i], items.first),
                                onTap: () => onSelect(row[i].value),
                              )
                            : const SizedBox.shrink(),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _Segment<T> extends StatelessWidget {
  const _Segment({required this.item, required this.selected, required this.onTap, this.first = false});

  final SegmentItem<T> item;
  final bool selected;
  final VoidCallback onTap;

  /// 一個都沒選時，Tab 停在第一個（網頁端的 radio 一組）。
  final bool first;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: item.enabled ? onTap : null,
      traverse: selected || first,
      radius: TapSizes.radiusMd * k,
      unit: k,
      child: Semantics(
        inMutuallyExclusiveGroup: true,
        checked: selected,
        enabled: item.enabled,
        label: item.note == null ? item.title : '${item.title} ${item.note}',
        excludeSemantics: true,
        onTap: item.enabled ? onTap : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: item.enabled ? onTap : null,
          child: Opacity(
            opacity: item.enabled ? 1 : 0.45,
            // 主題的掛勾樣式（`[data-part="segment"]`，選中的是 selected）：底、框、圓角、陰影（選中時框外那一圈是核心的
            // box-shadow，主題寫了 box-shadow 就照主題的）、標題的字色。
            child: ThemePart(
              part: 'segment',
              states: {if (selected) 'selected'},
              disabled: !item.enabled,
              effects: false,
              builder: (context, part) {
                final background = selected
                    ? c.brandSoft
                    : (TapTheme.of(context).dark ? colorMix(c.fg, 0.05, c.panelBg) : c.panelBg);
                final radius = BorderRadius.circular(TapSizes.radiusMd * k);
                final border = Border.all(color: selected ? c.brand : c.border, width: selected ? 1.5 * k : k);
                return Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: (selected ? 5.5 : 6) * k,
                    vertical: (selected ? 9.5 : 10) * k,
                  ),
                  decoration: part.isEmpty
                      ? BoxDecoration(color: background, borderRadius: radius, border: border)
                      : PartSurface(
                          part,
                          color: background,
                          radius: radius,
                          border: border,
                          current: c.fg,
                          scale: k,
                        ).decoration(context),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    spacing: 2 * k,
                    children: [
                      Text(
                        PartText.text(part, item.title),
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.visible,
                        textAlign: TextAlign.center,
                        style: PartText.style(
                          part,
                          TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w600, color: c.fg),
                        ),
                      ),
                      if (item.note != null)
                        Text(
                          item.note!,
                          maxLines: 1,
                          textAlign: TextAlign.center,
                          style: TapText.mono(10.2143, height: 11, color: selected ? c.brand : c.mutedFg),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// 單選清單（`.choice-list` 的一列，`.choice`）：左邊圓形的選取鈕，右邊名稱與一行等寬字的路徑。
class ChoiceItem<T> {
  const ChoiceItem({required this.value, required this.title, required this.note});

  final T value;
  final String title;
  final String note;
}

class ChoiceList<T> extends StatelessWidget {
  const ChoiceList({super.key, required this.label, required this.items, required this.value, required this.onSelect});

  final String label;
  final List<ChoiceItem<T>> items;

  /// 選中的那一個；沒有選中的（正在新增項目）是 null。
  final T? value;
  final ValueChanged<T> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      label: label,
      container: true,
      explicitChildNodes: true,
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(color: c.border),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        // 選中那一列的淡底跟著圓角裁掉（overflow: hidden）。
        child: ClipRRect(
          borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd * k, 1)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, item) in items.indexed)
                _Choice(
                  item: item,
                  first: index == 0,
                  selected: item.value == value,
                  onTap: () => onSelect(item.value),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Choice<T> extends StatelessWidget {
  const _Choice({required this.item, required this.first, required this.selected, required this.onTap});

  final ChoiceItem<T> item;
  final bool first;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: onTap,
      ring: RingStyle.inside,
      unit: k,
      child: Semantics(
        inMutuallyExclusiveGroup: true,
        checked: selected,
        label: item.title,
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: 50 * k),
            padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
            decoration: BoxDecoration(
              color: selected ? c.brandSoft : null,
              border: first ? null : Border(top: BorderSide(color: c.border)),
            ),
            child: Row(
              spacing: 12 * k,
              children: [
                RadioDot(on: selected),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.title,
                        style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                      ),
                      Text(
                        item.note,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(10.6786, height: 16.0179, color: c.mutedFg),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 圓形的選取鈕（`.choice input`）：16 見方，框 1.5；選中時框是品牌色、中間 8 的實心點放大出來（150ms）。
class RadioDot extends StatelessWidget {
  const RadioDot({super.key, required this.on});

  final bool on;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      width: 16 * k,
      height: 16 * k,
      decoration: BoxDecoration(
        color: c.bg,
        shape: BoxShape.circle,
        border: Border.all(color: on ? c.brand : c.borderStrong, width: 1.5 * k),
      ),
      alignment: Alignment.center,
      child: AnimatedScale(
        scale: on ? 1 : 0,
        duration: TapMotion.fast,
        curve: tapEase,
        child: Container(
          width: 8 * k,
          height: 8 * k,
          decoration: BoxDecoration(color: c.brandFill, shape: BoxShape.circle),
        ),
      ),
    );
  }
}

/// 一塊淡底的區域（`.inset-group`）：留白 12、裡面的東西間隔 12（[spacing] 是 0 時由裡面自己排間隔，給有負的外距
/// 的提示用）。
class InsetGroup extends StatelessWidget {
  const InsetGroup({super.key, required this.children, this.spacing = 12});

  final List<Widget> children;
  final double spacing;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.all(12 * k),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: spacing * k, children: children),
    );
  }
}

/// 開關（`input[role=switch]`）：36×20 的膠囊，關著是深一點的框色，開著是品牌色；白色圓點 16 滑到右邊（200ms）。
class TapSwitch extends StatelessWidget {
  const TapSwitch({super.key, required this.on, this.enabled = true});

  final bool on;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusRing(
      on: SwitchFocus.of(context),
      radius: TapSizes.radiusMd * k,
      unit: k,
      child: Opacity(
        opacity: enabled ? 1 : 0.4,
        // 主題的掛勾樣式（`[data-part="switch"]`，開著是 checked）：軌道的底、框、圓角、陰影。
        child: ThemePart(
          part: 'switch',
          states: {if (on) 'checked'},
          disabled: !enabled,
          effects: false,
          builder: (context, part) {
            final color = on ? c.brandFill : c.borderStrong;
            final radius = BorderRadius.circular(TapSizes.radiusMd * k);
            return AnimatedContainer(
              duration: TapMotion.fast,
              width: 36 * k,
              height: 20 * k,
              padding: EdgeInsets.all(2 * k),
              decoration: part.isEmpty
                  ? BoxDecoration(color: color, borderRadius: radius)
                  : PartSurface(part, color: color, radius: radius, current: c.fg, scale: k).decoration(context),
              child: AnimatedAlign(
                duration: TapMotion.normal,
                curve: tapEase,
                alignment: on ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(
                  width: 16 * k,
                  height: 16 * k,
                  decoration: BoxDecoration(
                    color: const Color(0xffffffff),
                    shape: BoxShape.circle,
                    // 0 1px 2px oklch(0 0 0 / 0.2)
                    boxShadow: [BoxShadow(color: const Color(0x33000000), offset: Offset(0, 1 * k), blurRadius: 2 * k)],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 一列開關（`.switch-row`）：左邊名稱與說明，右邊開關；整列都能點。[onChanged] 是 null 時按不下，
/// [dim] 時整列淡到 0.6（`.switch-row.is-disabled`）。
class SwitchRow extends StatelessWidget {
  const SwitchRow({
    super.key,
    required this.title,
    required this.note,
    required this.value,
    required this.onChanged,
    this.dim = false,
  });

  final String title;
  final String note;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool dim;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final enabled = onChanged != null;
    return FocusTap.builder(
      onTap: enabled ? () => onChanged!(!value) : null,
      builder: (context, focused) => SwitchFocus(
        on: focused,
        child: Semantics(
          toggled: value,
          enabled: enabled,
          label: title,
          excludeSemantics: true,
          onTap: enabled ? () => onChanged!(!value) : null,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: enabled ? () => onChanged!(!value) : null,
            child: Opacity(
              opacity: dim ? 0.6 : 1,
              child: Container(
                constraints: BoxConstraints(minHeight: 56 * k),
                padding: EdgeInsets.symmetric(vertical: 10 * k),
                child: Row(
                  spacing: 16 * k,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                          ),
                          SizedBox(height: 2 * k),
                          Text(note, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
                        ],
                      ),
                    ),
                    TapSwitch(on: value, enabled: enabled),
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

/// 可以展開的一段（`details.disclosure`）：一行說明前面一個小箭頭（展開時轉下來），點了展開或收起 [child]。
class Disclosure extends StatelessWidget {
  const Disclosure({super.key, required this.summary, required this.open, required this.onToggle, required this.child});

  final String summary;
  final bool open;
  final VoidCallback onToggle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TouchHitPad(
          enabled: touch,
          minHeight: 40,
          child: FocusTap(
            onTap: onToggle,
            radius: TapSizes.radiusXs * k,
            unit: k,
            child: Semantics(
              button: true,
              expanded: open,
              label: summary,
              excludeSemantics: true,
              onTap: onToggle,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onToggle,
                child: Container(
                  constraints: BoxConstraints(minHeight: hitOf(context)),
                  alignment: Alignment.centerLeft,
                  child: Row(
                    children: [
                      // ::before：6×6 的兩條邊轉 -45 度是「›」，展開時轉 45 度是「⌄」（150ms）。
                      Padding(
                        padding: EdgeInsets.fromLTRB(2 * k, 0, 10 * k, 0),
                        child: AnimatedRotation(
                          turns: open ? 0.125 : -0.125,
                          duration: TapMotion.fast,
                          child: SizedBox(
                            width: 6 * k,
                            height: 6 * k,
                            child: CustomPaint(painter: _Corner(c.fg2, 1.5 * k)),
                          ),
                        ),
                      ),
                      Text(summary, style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (open) child,
      ],
    );
  }
}

/// 右邊與下邊兩條邊（CSS 的 border-right、border-bottom，畫在方框裡面）。
class _Corner extends CustomPainter {
  _Corner(this.color, this.width);

  final Color color;
  final double width;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width;
    final inset = width / 2;
    canvas.drawPath(
      Path()
        ..moveTo(size.width - inset, 0)
        ..lineTo(size.width - inset, size.height - inset)
        ..lineTo(0, size.height - inset),
      paint,
    );
  }

  @override
  bool shouldRepaint(_Corner old) => old.color != color || old.width != width;
}

/// 將要執行的命令（`.command-preview`）：終端底色，綠色的「$」接著命令；底下一行小的灰字（在哪個目錄）。
class CommandPreview extends StatelessWidget {
  const CommandPreview({super.key, required this.command, this.note});

  final String command;
  final String? note;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final code = TapText.mono(11.6071, height: 19.5, color: c.codeFg);
    return Semantics(
      label: '将要执行的命令',
      container: true,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
        decoration: BoxDecoration(
          color: c.codeBg,
          border: Border.all(color: c.codeBorder, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 那一行的行高是外層的 13×1.5（命令是行內的小一號等寬字）。
            Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: r'$',
                    style: code.copyWith(color: c.hlAdd),
                  ),
                  TextSpan(text: ' $command'),
                ],
              ),
              style: code,
            ),
            if (note != null) ...[
              SizedBox(height: 4 * k),
              Text(note!, style: TapText.mono(10.2143, height: 11, color: c.hlMeta)),
            ],
          ],
        ),
      ),
    );
  }
}

/// 灰色的小字說明（`.form-note`）：12×縮放，行高 1.6；[spans] 裡可以夾等寬字（`code`）。
class FormNote extends StatelessWidget {
  const FormNote(this.spans, {super.key});

  /// 一段字：`(文字, 是不是 code)`。
  final List<(String, bool)> spans;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final style = TapText.sans(11.1429, height: 17.8286, color: c.mutedFg);
    return Text.rich(
      TextSpan(
        children: [
          for (final (text, code) in spans)
            TextSpan(
              text: text,
              style: code ? TapText.mono(11.1429, height: 17.8286, color: c.mutedFg) : null,
            ),
        ],
      ),
      style: style,
      strutStyle: lineStrut(11.1429, 1.6),
    );
  }
}

/// 一段夾著等寬字的文字：每一行照內文字的行高（[height] 倍），等寬字不把那一行撐高（網頁端的行框一樣高）。
StrutStyle lineStrut(double size, double height) => StrutStyle(
  fontFamily: TapText.sansFamily,
  fontFamilyFallback: TapText.sansFallback,
  fontSize: size,
  height: height,
  leadingDistribution: TextLeadingDistribution.even,
  forceStrutHeight: true,
);

/// 兩個大的分頁（`.mode-tabs`）：灰底膠囊，選中的那一格白底、淡淡的陰影。
class ModeTabs<T> extends StatelessWidget {
  const ModeTabs({super.key, required this.label, required this.tabs, required this.value, required this.onSelect});

  final String label;
  final List<(T, String)> tabs;
  final T value;
  final ValueChanged<T> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return TouchHitPad(
      enabled: touch,
      minHeight: 40,
      child: Semantics(
        label: label,
        container: true,
        explicitChildNodes: true,
        child: Container(
          padding: EdgeInsets.all(2 * k),
          decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
          child: Row(
            spacing: 2 * k,
            children: [
              for (final (id, text) in tabs)
                Expanded(
                  // 網頁端每一格是一顆按鈕（role="tab"，沒有方向鍵那一套）：每一格都停，外框跟著 --radius-sm 的圓角。
                  child: FocusTap(
                    onTap: () => onSelect(id),
                    radius: TapSizes.radiusSm * k,
                    unit: k,
                    child: Semantics(
                      button: true,
                      selected: id == value,
                      label: text,
                      excludeSemantics: true,
                      onTap: () => onSelect(id),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => onSelect(id),
                        child: Container(
                          height: 29.7143,
                          alignment: Alignment.center,
                          decoration: id == value
                              ? BoxDecoration(
                                  color: TapTheme.of(context).dark ? c.borderStrong : c.panelBg,
                                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                                  boxShadow: [
                                    BoxShadow(
                                      color: TapTheme.of(context).dark
                                          ? const Color(0x33000000)
                                          : const Color(0x1a141413),
                                      offset: Offset(0, 1 * k),
                                      blurRadius: 2 * k,
                                    ),
                                  ],
                                )
                              : null,
                          child: Text(
                            text,
                            style: TapText.sans(
                              12.0714,
                              height: 18.1071,
                              weight: FontWeight.w500,
                              color: id == value ? c.fg : c.mutedFg,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 次一層的分頁（history.css 的 `.history-agents`）：字的底下一條 2 的品牌色線，壓在整排的底線上。
class UnderlineTabs<T> extends StatelessWidget {
  const UnderlineTabs({
    super.key,
    required this.label,
    required this.tabs,
    required this.value,
    required this.onSelect,
    this.minHeight,
    this.baseline = true,
    this.tabularFigures = false,
    this.spoken,
    this.trailing,
    this.tabKey,
  });

  final String label;
  final List<(T, String)> tabs;
  final T value;
  final ValueChanged<T> onSelect;

  /// 觸控時給 36：每一格至少這麼高、這麼寬，格與格之間的空隙也算在左右兩格裡（點得到）；沒給時照網頁端的大小。
  final double? minHeight;

  /// 整排底下的底線；外面另外畫一條（例如跟別的控制項排成一排）時給 false，選中的線改貼著格子的底。
  final bool baseline;

  /// 字裡的數字用等寬數字（例如「成员 3/4」，數字變了寬度不跳）。
  final bool tabularFigures;

  /// 讀屏念的名稱；沒給時念畫面上的字。
  final String Function(T id)? spoken;

  /// 接在字後面的小元件（例如待處理的琥珀點），與字隔 4；回 null 時不畫。
  final Widget? Function(T id)? trailing;

  /// 每一格的 key（測試與預覽照它找）。
  final Key? Function(T id)? tabKey;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = minHeight != null;
    // 觸控時把格與格之間的 16.7 分給左右兩格當內距，空隙也點得到；滑鼠時照網頁端，只有字是按鈕。
    const gap = 16.7143;
    Widget tab(int index, T id, String text) {
      final style = TapText.sans(
        12.0714,
        height: 18.1071,
        weight: FontWeight.w500,
        color: id == value ? c.fg : c.mutedFg,
      );
      final shown = Text(
        text,
        style: tabularFigures ? style.copyWith(fontFeatures: const [FontFeature.tabularFigures()]) : style,
      );
      final extra = trailing?.call(id);
      final cell = Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            constraints: BoxConstraints(minHeight: minHeight ?? 0),
            alignment: touch ? Alignment.center : null,
            padding: const EdgeInsets.only(top: 5.5714, bottom: 6.5),
            child: extra == null
                ? shown
                : Row(mainAxisSize: MainAxisSize.min, spacing: 4 * cssPx(context), children: [shown, extra]),
          ),
          if (id == value)
            Positioned(
              left: 0,
              right: 0,
              bottom: baseline ? -1 : 0,
              height: 2 * cssPx(context),
              child: DecoratedBox(
                decoration: BoxDecoration(color: c.brand, borderRadius: BorderRadius.circular(1)),
              ),
            ),
        ],
      );
      final hit = touch
          ? ConstrainedBox(
              constraints: BoxConstraints(minWidth: minHeight!),
              child: Padding(
                padding: EdgeInsets.only(left: index == 0 ? 0 : gap / 2, right: index == tabs.length - 1 ? 0 : gap / 2),
                child: cell,
              ),
            )
          : cell;
      // 每一格是一顆按鈕（`.history-agents button`，role="tab"）：每一格都停，外框是方角。
      return FocusTap(
        key: tabKey?.call(id),
        onTap: () => onSelect(id),
        child: Semantics(
          button: true,
          selected: id == value,
          label: spoken?.call(id) ?? text,
          excludeSemantics: true,
          onTap: () => onSelect(id),
          child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => onSelect(id), child: hit),
        ),
      );
    }

    final row = Row(
      spacing: touch ? 0 : gap,
      children: [for (final (index, (id, text)) in tabs.indexed) tab(index, id, text)],
    );
    return Semantics(
      label: label,
      container: true,
      explicitChildNodes: true,
      child: baseline
          ? Container(
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: c.border)),
              ),
              child: row,
            )
          : row,
    );
  }
}

/// 一排可以換行的範圍膠囊（`.scope-chips` 與 `.chip`）：選中的框是主色、框內再一圈 1。
class ScopeChips<T> extends StatelessWidget {
  const ScopeChips({super.key, required this.label, required this.chips, required this.value, required this.onSelect});

  final String label;
  final List<(T, String)> chips;
  final T value;
  final ValueChanged<T> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final selected = chips.indexWhere((chip) => chip.$1 == value);
    // 一組 radio（`label.chip` 裡藏著 `input[type=radio]`）：Tab 只停選中的那一個，方向鍵換、焦點跟著。網頁端的輸入框是
    // 透明的（`.chip input { opacity: 0 }`），外框跟著看不到；照做，不畫外框。
    return RadioKeys(
      count: chips.length,
      selected: selected,
      onSelect: (index) => onSelect(chips[index].$1),
      child: Semantics(
        label: label,
        container: true,
        explicitChildNodes: true,
        child: Wrap(
          spacing: 6 * k,
          runSpacing: 6 * k,
          children: [
            for (final (index, (id, text)) in chips.indexed)
              TouchHitPad(
                enabled: touch,
                minHeight: 40,
                child: FocusTap(
                  onTap: () => onSelect(id),
                  ring: null,
                  traverse: index == selected || (selected < 0 && index == 0),
                  child: Semantics(
                    inMutuallyExclusiveGroup: true,
                    checked: id == value,
                    label: text,
                    excludeSemantics: true,
                    onTap: () => onSelect(id),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => onSelect(id),
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 26),
                        // 選中：框是主色，框內再一圈 1（inset 0 0 0 1px），看起來是 2 的框；多的那 1 往內長，字的位置不動。
                        padding: EdgeInsets.symmetric(horizontal: (id == value ? 11 : 12) * k),
                        decoration: BoxDecoration(
                          color: c.bg,
                          borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                          border: Border.all(color: id == value ? c.brand : c.border, width: id == value ? 2 : 1),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                text,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(11.6071, height: 17.4107, color: id == value ? c.fg : c.fg2),
                              ),
                            ),
                          ],
                        ),
                      ),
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
