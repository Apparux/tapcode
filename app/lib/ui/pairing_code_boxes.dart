// 8 位短配對碼分段輸入框（4 + 4 八格，`[ ][ ][ ][ ] — [ ][ ][ ][ ]`）與已掃碼配對資訊提示卡。
// 底層採用單一 CupertinoTextField + TextInputFormatter + Semantics(label: '配对码', textField: true)：
// - 支援不分大小寫輸入（小寫即時轉為大寫顯示），自動忽略連字號 `-`、`—`、底線與空白；
// - 支援一次性貼上完整 `ABCD-2345` 或 `abcd2345`，支援跨格連續退格與 Enter 送出；
// - 完整保留行動端螢幕鍵盤、桌面端快捷鍵貼上、讀屏語意與元件測試 `enterText`。
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/color_mix.dart';
import '../theme/theme.dart';
import 'controls.dart';
import 'cursor_blink.dart';
import 'form.dart' show cssPx;
import 'icon.dart';
import 'ui_scale.dart';

/// 將任意配對短碼輸入正規化為最多 8 位大寫英數（濾除 `-`、`—`、空白與非 ASCII 英數字元）。
String normalizeShortPairingDigits(String raw) {
  final buffer = StringBuffer();
  for (final unit in raw.codeUnits) {
    if (unit >= 0x30 && unit <= 0x39) {
      buffer.writeCharCode(unit);
    } else if (unit >= 0x41 && unit <= 0x5A) {
      buffer.writeCharCode(unit);
    } else if (unit >= 0x61 && unit <= 0x7A) {
      buffer.writeCharCode(unit - 0x20);
    }
    if (buffer.length >= 8) break;
  }
  return buffer.toString();
}

/// 8 位配對碼輸入格式化器：不分大小寫轉大寫，自動略過 `-` 與空白，最多保留 8 碼。
class PairingShortCodeFormatter extends TextInputFormatter {
  const PairingShortCodeFormatter();

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final cleaned = normalizeShortPairingDigits(newValue.text);
    final rawBeforeCursor = newValue.selection.isValid && newValue.selection.end >= 0
        ? newValue.text.substring(0, math.min(newValue.selection.end, newValue.text.length))
        : newValue.text;
    final cursor = math.min(normalizeShortPairingDigits(rawBeforeCursor).length, cleaned.length);
    return TextEditingValue(
      text: cleaned,
      selection: TextSelection.collapsed(offset: cursor),
    );
  }
}

/// `4 + 4` 八格配對碼輸入框，中間固定顯示連字號，使用者無需手動輸入 `-`。
class PairingCodeBoxes extends StatefulWidget {
  const PairingCodeBoxes({
    super.key,
    required this.controller,
    this.focusNode,
    this.label = '配对码',
    this.hintRight = '不区分大小写 · 支持粘贴',
    this.enabled = true,
    this.autofocus = false,
    this.gap = 6,
    this.onChanged,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final FocusNode? focusNode;
  final String label;
  final String? hintRight;
  final bool enabled;
  final bool autofocus;
  final double gap;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<PairingCodeBoxes> createState() => _PairingCodeBoxesState();
}

class _PairingCodeBoxesState extends State<PairingCodeBoxes> {
  FocusNode? _ownFocus;

  FocusNode get _focus => widget.focusNode ?? (_ownFocus ??= FocusNode());

  @override
  void initState() {
    super.initState();
    _focus.addListener(_rebuild);
    widget.controller.addListener(_rebuild);
  }

  @override
  void didUpdateWidget(covariant PairingCodeBoxes oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      (oldWidget.focusNode ?? _ownFocus)?.removeListener(_rebuild);
      if (widget.focusNode != null) {
        _ownFocus?.dispose();
        _ownFocus = null;
      }
      _focus.addListener(_rebuild);
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_rebuild);
      widget.controller.addListener(_rebuild);
    }
  }

  @override
  void dispose() {
    (widget.focusNode ?? _ownFocus)?.removeListener(_rebuild);
    _ownFocus?.dispose();
    widget.controller.removeListener(_rebuild);
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final unit = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final k = cssPx(context);
    final digits = normalizeShortPairingDigits(widget.controller.text);
    final focused = _focus.hasFocus && widget.enabled;
    final rawCursor = widget.controller.selection.isValid && widget.controller.selection.end >= 0
        ? widget.controller.selection.end
        : digits.length;
    final activeIndex = digits.length >= 8 ? 7 : rawCursor.clamp(0, 7);

    Widget cell(int index) {
      final hasChar = index < digits.length;
      final ch = hasChar ? digits[index] : '';
      final isActive = focused && index == activeIndex;
      final borderColor = isActive
          ? c.brand
          : hasChar
          ? mix(c.brand, 0.36, c.border, space: MixSpace.oklab)
          : c.border;
      final bgColor = !widget.enabled
          ? c.muted
          : isActive
          ? mix(c.brand, 0.05, c.bg, space: MixSpace.oklab)
          : c.bg;
      return Expanded(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 44 * k),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 110),
            height: 42 * k,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: bgColor,
              border: Border.all(color: borderColor, width: isActive ? 1.5 * k : k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              boxShadow: isActive ? [BoxShadow(color: c.ring, spreadRadius: 2 * k, blurRadius: 0)] : null,
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                if (hasChar)
                  Text(
                    ch,
                    style: TapText.mono(
                      15.5,
                      height: 20,
                      weight: FontWeight.w600,
                      color: widget.enabled ? c.fg : c.mutedFg,
                    ).copyWith(leadingDistribution: TextLeadingDistribution.even),
                  )
                else if (!isActive)
                  Container(
                    width: 4 * k,
                    height: 4 * k,
                    decoration: BoxDecoration(
                      color: mix(c.mutedFg, 0.32, c.bg, space: MixSpace.oklab),
                      shape: BoxShape.circle,
                    ),
                  ),
                if (isActive && !hasChar)
                  Positioned(
                    bottom: 8 * k,
                    child: Container(
                      width: 12 * k,
                      height: 1.8 * k,
                      decoration: BoxDecoration(color: c.brand, borderRadius: BorderRadius.circular(2 * k)),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    return Semantics(
      label: widget.label,
      textField: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.enabled ? _focus.requestFocus : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ExcludeSemantics(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    widget.label,
                    style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
                  ),
                  if (widget.hintRight != null && widget.hintRight!.isNotEmpty)
                    Flexible(
                      child: Text(
                        widget.hintRight!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(10.6786, height: 17.4107, color: c.mutedFg),
                      ),
                    ),
                ],
              ),
            ),
            SizedBox(height: widget.gap * unit),
            Stack(
              alignment: Alignment.center,
              children: [
                ExcludeSemantics(
                  child: Row(
                    children: [
                      for (var i = 0; i < 4; i++) ...[if (i > 0) SizedBox(width: 5 * k), cell(i)],
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: 6 * k),
                        child: Text(
                          '—',
                          style: TapText.mono(
                            14,
                            height: 18,
                            weight: FontWeight.w600,
                            color: c.mutedFg,
                          ).copyWith(leadingDistribution: TextLeadingDistribution.even),
                        ),
                      ),
                      for (var i = 4; i < 8; i++) ...[if (i > 4) SizedBox(width: 5 * k), cell(i)],
                    ],
                  ),
                ),
                Positioned.fill(
                  child: Center(
                    child: CupertinoTextField(
                      cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                      controller: widget.controller,
                      focusNode: _focus,
                      enabled: widget.enabled,
                      autofocus: widget.autofocus,
                      decoration: null,
                      padding: EdgeInsets.zero,
                      showCursor: false,
                      cursorColor: const Color(0x00000000),
                      style: TapText.mono(16, height: 42 * k, color: const Color(0x00000000)),
                      placeholder: '输入 8 位配对码',
                      placeholderStyle: TapText.sans(13, height: 42 * k, color: const Color(0x00000000)),
                      autocorrect: false,
                      enableSuggestions: false,
                      keyboardType: TextInputType.visiblePassword,
                      textCapitalization: TextCapitalization.characters,
                      inputFormatters: const [PairingShortCodeFormatter()],
                      onChanged: (val) => widget.onChanged?.call(val),
                      onSubmitted: (val) => widget.onSubmitted?.call(val),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 掃描二維碼後尚未直接連線（例如掃到 127.0.0.1 待補充地址，或點擊「取消 / 修改地址」返回修改 IP）時顯示的確認卡片：
/// 保留已掃到的 32 位二維碼配對碼，不塞入 8 位短碼框，允許使用者修改上方地址後直接連線。
class ScannedPairingCard extends StatelessWidget {
  const ScannedPairingCard({super.key, required this.onClearToManual});

  final VoidCallback onClearToManual;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
      decoration: BoxDecoration(
        color: mix(c.success, theme.dark ? 0.14 : 0.08, c.surface, space: MixSpace.oklab),
        border: Border.all(
          color: mix(c.success, 0.38, c.border, space: MixSpace.oklab),
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              TapIconView(TapIcon.circleCheck, size: 15 * k, color: c.success),
              Expanded(
                child: Text(
                  '已读取二维码配对信息',
                  style: TapText.sans(12.0714, height: 18.0, weight: FontWeight.w600, color: c.fg),
                ),
              ),
              TapTextButton(label: '改用 8 位配对码', size: 11.1429, onPressed: onClearToManual),
            ],
          ),
          Text('确认或修改上方服务器地址后可直接点击下方按钮连接，无需重新扫码。', style: TapText.sans(11.1429, height: 17.0, color: c.fg2)),
        ],
      ),
    );
  }
}
