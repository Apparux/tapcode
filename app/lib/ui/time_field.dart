// 定時任務「几点」的時間欄位（網頁端 AutomationsPage.tsx 的 `<input type="time" step={60}>`，樣式照 automations.css 的
// `.auto-editor input[type='time']`：40 高、左右留 12、框 1、圓角 10、字 14×縮放）。網頁端在 iPhone 上點了是系統的時間
// 滾輪；這裡點了在欄位旁浮出 Cupertino 的 24 小時制滾輪時間選擇，原生與
// Flutter 網頁版都一樣（滑鼠可以拖、捲）。點滾輪外面、再點一次欄位或按 Esc 收起；收起時交給 [TimeField.onDone]（網頁端
// 離開欄位時才存）。
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'float_portal.dart';
import 'form.dart' show cssPx;
import 'theme_surface.dart';
import 'key_focus.dart';

/// 滾輪那一塊的大小（iOS 系統的時間滾輪：216 高）。
const _wheelWidth = 240.0;
const _wheelHeight = 216.0;

/// 「09:00」換成時與分；讀不懂時是 null。
({int hour, int minute})? parseClock(String text) {
  final match = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(text.trim());
  if (match == null) return null;
  final hour = int.parse(match.group(1)!);
  final minute = int.parse(match.group(2)!);
  if (hour > 23 || minute > 59) return null;
  return (hour: hour, minute: minute);
}

/// 時與分寫成「09:00」（`<input type="time">` 的值）。
String clockText(int hour, int minute) => '${'$hour'.padLeft(2, '0')}:${'$minute'.padLeft(2, '0')}';

class TimeField extends StatefulWidget {
  const TimeField({super.key, required this.label, required this.value, required this.onChanged, required this.onDone});

  /// 欄位上方的名稱（`.input-label`），也是無障礙的名稱。
  final String label;

  /// 現在的時間（「09:00」）；空的或讀不懂時欄位寫「--:--」，滾輪從 09:00 開始。
  final String value;

  /// 轉動滾輪：新的時間（「21:30」）。
  final ValueChanged<String> onChanged;

  /// 收起滾輪（網頁端離開欄位）：存。
  final VoidCallback onDone;

  @override
  State<TimeField> createState() => _TimeFieldState();
}

class _TimeFieldState extends State<TimeField> {
  final _portal = FloatPortalController();

  void _toggle() => _portal.isShowing ? _close() : _open();

  void _open() {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(_portal.show);
  }

  void _close() {
    if (!_portal.isShowing) return;
    setState(_portal.hide);
    widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final open = _portal.isShowing;
    final clock = parseClock(widget.value);
    final shown = clock == null ? '--:--' : clockText(clock.hour, clock.minute);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ExcludeSemantics(
          child: Text(
            widget.label,
            style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
          ),
        ),
        // `.input-label` 的 gap 6 加上欄位自己的 margin-top 6。
        SizedBox(height: 12 * k),
        FloatPortal.layoutBuilder(
          controller: _portal,
          onPop: _close,
          overlayChildBuilder: _wheel,
          child: FocusTap(
            onTap: _toggle,
            radius: TapSizes.radiusMd * cssPx(context),
            unit: cssPx(context),
            child: Semantics(
              button: true,
              container: true,
              expanded: open,
              label: widget.label,
              value: shown,
              onTap: _toggle,
              excludeSemantics: true,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggle,
                child: AnimatedContainer(
                  duration: TapMotion.fast,
                  height: 40 * k,
                  padding: EdgeInsets.symmetric(horizontal: 12 * k),
                  alignment: Alignment.centerLeft,
                  // 打開滾輪時跟輸入框拿到焦點一樣：淡品牌色的框與外圈。
                  decoration: BoxDecoration(
                    color: c.bg,
                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                    border: Border.all(color: open ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
                    boxShadow: [if (open) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3)],
                  ),
                  child: Text(
                    shown,
                    style: TapText.sans(
                      13,
                      height: 19.5,
                      color: c.fg,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 浮出的滾輪：在欄位下方、靠左（下方放不下時放在上方），點外面收起。
  Widget _wheel(BuildContext context, OverlayChildLayoutInfo info) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final room = info.overlaySize;
    final insets = MediaQuery.paddingOf(context) + MediaQuery.viewInsetsOf(context);
    final below = anchor.bottom + 6 + _wheelHeight <= room.height - insets.bottom - 8;
    final top = below ? anchor.bottom + 6 : (anchor.top - 6 - _wheelHeight).clamp(insets.top + 8, room.height);
    final width = _wheelWidth > anchor.width ? anchor.width : _wheelWidth;
    final clock = parseClock(widget.value) ?? (hour: 9, minute: 0);
    return Shortcuts(
      shortcuts: const {SingleActivator(LogicalKeyboardKey.escape): DismissIntent()},
      child: Actions(
        actions: {DismissIntent: CallbackAction<DismissIntent>(onInvoke: (_) => _close())},
        child: Focus(
          autofocus: true,
          child: Stack(
            children: [
              // 點外面收起（不畫東西、不給名稱：照名稱找不會找到它）。
              Positioned.fill(
                child: GestureDetector(behavior: HitTestBehavior.opaque, excludeFromSemantics: true, onTap: _close),
              ),
              Positioned(
                left: anchor.left,
                top: top,
                width: width,
                height: _wheelHeight,
                // 浮出的面板：底照 --panel-bg，主題寫了 --panel-backdrop 時後面是毛玻璃（見 ui/theme_surface.dart）。
                child: GlassContainer(
                  clipBehavior: Clip.antiAlias,
                  decoration: surfaceDecoration(
                    context,
                    paint: ThemePaints.of(context).panel,
                    color: c.panelBg,
                    border: Border.all(color: c.border),
                    borderRadius: BorderRadius.circular(TapSizes.radiusLg),
                    boxShadow: theme.shadows.shadowFloat,
                    inset: theme.shadows.floatInset,
                  ),
                  child: CupertinoTheme(
                    data: CupertinoThemeData(
                      brightness: theme.dark ? Brightness.dark : Brightness.light,
                      primaryColor: c.brand,
                      textTheme: CupertinoTextThemeData(dateTimePickerTextStyle: TapText.sans(20, color: c.fg)),
                    ),
                    child: CupertinoDatePicker(
                      mode: CupertinoDatePickerMode.time,
                      use24hFormat: true,
                      initialDateTime: DateTime(2000, 1, 1, clock.hour, clock.minute),
                      onDateTimeChanged: (time) => widget.onChanged(clockText(time.hour, time.minute)),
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
