// 成員休假的日期與時間選擇器。
// 沿用 ui/time_field.dart 的浮層樣式：在欄位旁以 FloatPortal 浮出 GlassContainer（手機與電腦相同，不從底部彈出），
// 點外面、再點欄位或按 Esc 收起。日期用月曆（可選「不选日期」切回手動銷假），時間用 24 小時制滾輪。
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../../logic/team.dart' show formatVacationDate, formatVacationTime;
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart' show TapTextButton;
import '../../ui/float_portal.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/theme_surface.dart';
import '../../ui/ui_scale.dart';

typedef VacationDateValue = ({int year, int month, int day});
typedef VacationTimeValue = ({int hour, int minute});

const _datePopupWidth = 280.0;
const _datePopupHeight = 382.0;
const _timePopupWidth = 232.0;
const _timeWheelHeight = 196.0;
const _timePopupHeight = 240.0;
const _weekdays = ['日', '一', '二', '三', '四', '五', '六'];

int _dayKey(VacationDateValue d) => d.year * 10000 + d.month * 100 + d.day;

VacationDateValue _addDays(VacationDateValue base, int days) {
  final next = DateTime.utc(base.year, base.month, base.day + days);
  return (year: next.year, month: next.month, day: next.day);
}

/// 休假回歸日期選擇器：點擊在欄位旁浮出月曆，可選日期或點「不选日期」切換為手動銷假。
class VacationDatePickerField extends StatefulWidget {
  const VacationDatePickerField({
    super.key,
    required this.value,
    required this.minDate,
    required this.onChanged,
    this.enabled = true,
  });

  /// 目前選中的日期；null 表示不選日期（手動銷假）。
  final VacationDateValue? value;

  /// 本機今天（早於此日的日期灰化不可選）。
  final VacationDateValue minDate;

  /// 選定新日期或清除（null）。
  final ValueChanged<VacationDateValue?> onChanged;
  final bool enabled;

  @override
  State<VacationDatePickerField> createState() => _VacationDatePickerFieldState();
}

class _VacationDatePickerFieldState extends State<VacationDatePickerField> {
  final _portal = FloatPortalController();
  late int _viewYear = (widget.value ?? widget.minDate).year;
  late int _viewMonth = (widget.value ?? widget.minDate).month;

  void _toggle() {
    if (!widget.enabled) return;
    _portal.isShowing ? _close() : _open();
  }

  void _open() {
    FocusManager.instance.primaryFocus?.unfocus();
    final focus = widget.value ?? widget.minDate;
    _viewYear = focus.year;
    _viewMonth = focus.month;
    setState(_portal.show);
  }

  void _close() {
    if (!_portal.isShowing) return;
    setState(_portal.hide);
  }

  void _shiftMonth(int delta) {
    final next = DateTime.utc(_viewYear, _viewMonth + delta, 1);
    setState(() {
      _viewYear = next.year;
      _viewMonth = next.month;
    });
  }

  void _pick(VacationDateValue? next) {
    widget.onChanged(next);
    _close();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final open = _portal.isShowing;
    final val = widget.value;
    final shown = val == null ? '不选日期' : formatVacationDate(val.year, val.month, val.day);

    return FloatPortal.layoutBuilder(
      controller: _portal,
      onPop: _close,
      overlayChildBuilder: _calendarPopup,
      child: FocusTap(
        onTap: widget.enabled ? _toggle : null,
        radius: TapSizes.radiusMd * k,
        unit: k,
        child: Semantics(
          button: true,
          container: true,
          enabled: widget.enabled,
          expanded: open,
          label: '选择回归日期',
          value: shown,
          onTap: widget.enabled ? _toggle : null,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.enabled ? _toggle : null,
              child: AnimatedContainer(
                duration: TapMotion.fast,
                height: (touch ? 38 : 34) * k,
                padding: EdgeInsets.symmetric(horizontal: 10 * k),
                decoration: BoxDecoration(
                  color: c.bg,
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                  border: Border.all(color: open ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
                  boxShadow: [if (open) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3)],
                ),
                child: Row(
                  spacing: 6 * k,
                  children: [
                    TapIconView(TapIcon.calendarClock, size: 13.5, color: open ? c.brand : c.mutedFg),
                    Expanded(
                      child: Text(
                        shown,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(
                          12.2,
                          height: 17.0,
                          color: val == null ? c.mutedFg : c.fg,
                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                    ),
                    TapIconView(TapIcon.chevronDown, size: 12, color: c.mutedFg),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _calendarPopup(BuildContext context, OverlayChildLayoutInfo info) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final cellHeight = (touch ? 38.0 : 36.0) * k;
    final popupHeight = touch ? _datePopupHeight : 368.0;
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final room = info.overlaySize;
    final insets = MediaQuery.paddingOf(context) + MediaQuery.viewInsetsOf(context);
    final width = math.min(_datePopupWidth, math.max(220.0, room.width - 16));
    final maxLeft = math.max(8.0, room.width - width - 8);
    final left = anchor.left.clamp(8.0, maxLeft);
    final below = anchor.bottom + 6 + popupHeight <= room.height - insets.bottom - 8;
    final maxTop = math.max(insets.top + 8, room.height - insets.bottom - popupHeight - 8);
    final top = below ? anchor.bottom + 6 : (anchor.top - 6 - popupHeight).clamp(insets.top + 8, maxTop);

    final firstWeekday = DateTime.utc(_viewYear, _viewMonth, 1).weekday % 7; // 週日為 0
    final daysInMonth = DateTime.utc(_viewYear, _viewMonth + 1, 0).day;
    final minKey = _dayKey(widget.minDate);
    final selectedKey = widget.value == null ? null : _dayKey(widget.value!);
    final canPrevMonth =
        _viewYear > widget.minDate.year || (_viewYear == widget.minDate.year && _viewMonth > widget.minDate.month);

    final cells = <VacationDateValue?>[
      for (var i = 0; i < firstWeekday; i++) null,
      for (var day = 1; day <= daysInMonth; day++) (year: _viewYear, month: _viewMonth, day: day),
    ];
    while (cells.length % 7 != 0) {
      cells.add(null);
    }
    final rows = <List<VacationDateValue?>>[for (var i = 0; i < cells.length; i += 7) cells.sublist(i, i + 7)];

    Widget navBtn({required TapIcon icon, required String label, required VoidCallback? onTap}) => Semantics(
      button: true,
      container: true,
      enabled: onTap != null,
      label: label,
      excludeSemantics: true,
      onTap: onTap,
      child: MouseRegion(
        cursor: onTap != null ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: 36 * k,
            height: 36 * k,
            child: Center(
              child: TapIconView(icon, size: 15, color: onTap != null ? c.fg2 : c.mutedFg.withValues(alpha: 0.35)),
            ),
          ),
        ),
      ),
    );

    return Shortcuts(
      shortcuts: const {SingleActivator(LogicalKeyboardKey.escape): DismissIntent()},
      child: Actions(
        actions: {DismissIntent: CallbackAction<DismissIntent>(onInvoke: (_) => _close())},
        child: Focus(
          autofocus: true,
          child: Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(behavior: HitTestBehavior.opaque, excludeFromSemantics: true, onTap: _close),
              ),
              Positioned(
                left: left,
                top: top,
                width: width,
                child: Semantics(
                  container: true,
                  explicitChildNodes: true,
                  label: '选择回归日期面板',
                  child: GlassContainer(
                    clipBehavior: Clip.antiAlias,
                    padding: EdgeInsets.all(10 * k),
                    decoration: surfaceDecoration(
                      context,
                      paint: ThemePaints.of(context).panel,
                      color: c.panelBg,
                      border: Border.all(color: c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusLg),
                      boxShadow: theme.shadows.shadowFloat,
                      inset: theme.shadows.floatInset,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 6 * k,
                      children: [
                        Row(
                          children: [
                            navBtn(
                              icon: TapIcon.chevronLeft,
                              label: '上个月',
                              onTap: canPrevMonth ? () => _shiftMonth(-1) : null,
                            ),
                            Expanded(
                              child: Text(
                                '$_viewYear 年 $_viewMonth 月',
                                textAlign: TextAlign.center,
                                style: TapText.sans(
                                  12.4,
                                  height: 18.0,
                                  weight: FontWeight.w600,
                                  color: c.fg,
                                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                              ),
                            ),
                            navBtn(icon: TapIcon.chevronRight, label: '下个月', onTap: () => _shiftMonth(1)),
                          ],
                        ),
                        Row(
                          children: [
                            for (final wd in _weekdays)
                              Expanded(
                                child: Text(
                                  wd,
                                  textAlign: TextAlign.center,
                                  style: TapText.sans(10.5, height: 15.0, color: c.mutedFg),
                                ),
                              ),
                          ],
                        ),
                        for (final row in rows)
                          Row(
                            children: [
                              for (final cell in row)
                                Expanded(
                                  child: cell == null
                                      ? SizedBox(height: cellHeight)
                                      : Builder(
                                          builder: (context) {
                                            final key = _dayKey(cell);
                                            final disabled = key < minKey;
                                            final isToday = key == minKey;
                                            final isSelected = selectedKey == key;
                                            final dateStr = formatVacationDate(cell.year, cell.month, cell.day);
                                            return Semantics(
                                              button: true,
                                              container: true,
                                              enabled: !disabled,
                                              selected: isSelected,
                                              label: '选择 $dateStr',
                                              excludeSemantics: true,
                                              onTap: disabled ? null : () => _pick(cell),
                                              child: MouseRegion(
                                                cursor: disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
                                                child: GestureDetector(
                                                  behavior: HitTestBehavior.opaque,
                                                  onTap: disabled ? null : () => _pick(cell),
                                                  child: Container(
                                                    height: cellHeight,
                                                    margin: EdgeInsets.all(1 * k),
                                                    alignment: Alignment.center,
                                                    decoration: BoxDecoration(
                                                      color: isSelected ? c.brand : null,
                                                      border: isToday && !isSelected
                                                          ? Border.all(color: c.brand.withValues(alpha: 0.65), width: k)
                                                          : null,
                                                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                                                    ),
                                                    child: Text(
                                                      '${cell.day}',
                                                      style: TapText.sans(
                                                        11.8,
                                                        height: 16.0,
                                                        weight: isSelected || isToday
                                                            ? FontWeight.w600
                                                            : FontWeight.w400,
                                                        color: isSelected
                                                            ? c.brandFg
                                                            : disabled
                                                            ? c.mutedFg.withValues(alpha: 0.35)
                                                            : c.fg,
                                                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                ),
                            ],
                          ),
                        Container(height: k, color: c.border),
                        Row(
                          spacing: 4 * k,
                          children: [
                            TapTextButton(label: '今天', onPressed: () => _pick(widget.minDate)),
                            TapTextButton(label: '明天', onPressed: () => _pick(_addDays(widget.minDate, 1))),
                            const Spacer(),
                            TapTextButton(label: '不选日期', onPressed: () => _pick(null)),
                          ],
                        ),
                      ],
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

/// 休假回歸時間選擇器：點擊在欄位旁浮出 24 小時制滾輪（與 ui/time_field.dart 同款，手機不從底部彈出）。
class VacationTimePickerField extends StatefulWidget {
  const VacationTimePickerField({super.key, required this.value, required this.onChanged, this.enabled = true});

  final VacationTimeValue value;
  final ValueChanged<VacationTimeValue> onChanged;
  final bool enabled;

  @override
  State<VacationTimePickerField> createState() => _VacationTimePickerFieldState();
}

class _VacationTimePickerFieldState extends State<VacationTimePickerField> {
  final _portal = FloatPortalController();
  late VacationTimeValue _openSeed = widget.value;

  void _toggle() {
    if (!widget.enabled) return;
    _portal.isShowing ? _close() : _open();
  }

  void _open() {
    FocusManager.instance.primaryFocus?.unfocus();
    _openSeed = widget.value;
    setState(_portal.show);
  }

  void _close() {
    if (!_portal.isShowing) return;
    setState(_portal.hide);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final open = _portal.isShowing;
    final shown = formatVacationTime(widget.value.hour, widget.value.minute);

    return FloatPortal.layoutBuilder(
      controller: _portal,
      onPop: _close,
      overlayChildBuilder: _wheelPopup,
      child: FocusTap(
        onTap: widget.enabled ? _toggle : null,
        radius: TapSizes.radiusMd * k,
        unit: k,
        child: Semantics(
          button: true,
          container: true,
          enabled: widget.enabled,
          expanded: open,
          label: '选择回归时间',
          value: shown,
          onTap: widget.enabled ? _toggle : null,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.enabled ? _toggle : null,
              child: AnimatedContainer(
                duration: TapMotion.fast,
                height: (touch ? 38 : 34) * k,
                padding: EdgeInsets.symmetric(horizontal: 10 * k),
                decoration: BoxDecoration(
                  color: c.bg,
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                  border: Border.all(color: open ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
                  boxShadow: [if (open) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3)],
                ),
                child: Row(
                  spacing: 6 * k,
                  children: [
                    TapIconView(TapIcon.clock, size: 13.5, color: open ? c.brand : c.mutedFg),
                    Expanded(
                      child: Text(
                        shown,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(
                          12.2,
                          height: 17.0,
                          color: c.fg,
                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                    ),
                    TapIconView(TapIcon.chevronDown, size: 12, color: c.mutedFg),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _wheelPopup(BuildContext context, OverlayChildLayoutInfo info) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final room = info.overlaySize;
    final insets = MediaQuery.paddingOf(context) + MediaQuery.viewInsetsOf(context);
    final width = math.min(_timePopupWidth, math.max(196.0, room.width - 16));
    final maxLeft = math.max(8.0, room.width - width - 8);
    // 時間欄通常在右側，對齊欄位右緣再夾在視口內。
    final left = (anchor.right - width).clamp(8.0, maxLeft);
    final below = anchor.bottom + 6 + _timePopupHeight <= room.height - insets.bottom - 8;
    final maxTop = math.max(insets.top + 8, room.height - insets.bottom - _timePopupHeight - 8);
    final top = below ? anchor.bottom + 6 : (anchor.top - 6 - _timePopupHeight).clamp(insets.top + 8, maxTop);

    return Shortcuts(
      shortcuts: const {SingleActivator(LogicalKeyboardKey.escape): DismissIntent()},
      child: Actions(
        actions: {DismissIntent: CallbackAction<DismissIntent>(onInvoke: (_) => _close())},
        child: Focus(
          autofocus: true,
          child: Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(behavior: HitTestBehavior.opaque, excludeFromSemantics: true, onTap: _close),
              ),
              Positioned(
                left: left,
                top: top,
                width: width,
                child: Semantics(
                  container: true,
                  explicitChildNodes: true,
                  label: '选择回归时间面板',
                  child: GlassContainer(
                    clipBehavior: Clip.antiAlias,
                    decoration: surfaceDecoration(
                      context,
                      paint: ThemePaints.of(context).panel,
                      color: c.panelBg,
                      border: Border.all(color: c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusLg),
                      boxShadow: theme.shadows.shadowFloat,
                      inset: theme.shadows.floatInset,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          height: _timeWheelHeight,
                          child: CupertinoTheme(
                            data: CupertinoThemeData(
                              brightness: theme.dark ? Brightness.dark : Brightness.light,
                              primaryColor: c.brand,
                              textTheme: CupertinoTextThemeData(dateTimePickerTextStyle: TapText.sans(19, color: c.fg)),
                            ),
                            child: CupertinoDatePicker(
                              mode: CupertinoDatePickerMode.time,
                              use24hFormat: true,
                              initialDateTime: DateTime(2000, 1, 1, _openSeed.hour, _openSeed.minute),
                              onDateTimeChanged: (time) => widget.onChanged((hour: time.hour, minute: time.minute)),
                            ),
                          ),
                        ),
                        Container(height: k, color: c.border),
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 4 * k),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [TapTextButton(label: '完成', onPressed: _close)],
                          ),
                        ),
                      ],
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
