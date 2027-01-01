// 程式碼編輯器的搜尋列（⌘F／Ctrl+F 或工具列「查找」按鈕打開）：排在編輯器底下，輸入框 Enter 找下一個、Shift+Enter
// 找上一個，取代框 Enter 取代，Esc 收起；觸控端放大按鈕與核取方塊熱區至 ≥34px。
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../logic/code_search.dart';
import '../theme/theme.dart';
import 'code_editor_view.dart' show CodeLook;
import 'controls.dart' show TouchHitPad;
import 'cursor_blink.dart';
import 'float_portal.dart' show RouteBackScope;
import 'icon.dart';
import 'key_focus.dart';
import '../platform/text_input.dart';
import 'ui_scale.dart';

class CodeSearchPanel extends StatefulWidget {
  const CodeSearchPanel({
    super.key,
    required this.query,
    required this.focusNode,
    required this.request,
    required this.readOnly,
    required this.look,
    required this.onQuery,
    required this.onNext,
    required this.onPrevious,
    required this.onReplace,
    required this.onReplaceAll,
    required this.onClose,
  });

  final CodeQuery query;
  final FocusNode focusNode;

  /// 每次觸發查找加一：把游標放進搜尋框、選起裡面的字。
  final int request;
  final bool readOnly;
  final CodeLook look;
  final ValueChanged<CodeQuery> onQuery;
  final VoidCallback onNext;
  final VoidCallback onPrevious;
  final VoidCallback onReplace;
  final VoidCallback onReplaceAll;
  final VoidCallback onClose;

  @override
  State<CodeSearchPanel> createState() => _CodeSearchPanelState();
}

class _CodeSearchPanelState extends State<CodeSearchPanel> {
  late final _find = TextEditingController(text: widget.query.search);
  late final _replace = TextEditingController(text: widget.query.replace);
  final _replaceFocus = FocusNode(debugLabel: 'CodeSearchPanel replace');

  @override
  void initState() {
    super.initState();
    _focusFind();
  }

  @override
  void didUpdateWidget(CodeSearchPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget;
    if (widget.query.search != _find.text) _find.text = widget.query.search;
    if (widget.query.replace != _replace.text) _replace.text = widget.query.replace;
    if (old.request != widget.request) _focusFind();
  }

  @override
  void dispose() {
    _find.dispose();
    _replace.dispose();
    _replaceFocus.dispose();
    super.dispose();
  }

  void _focusFind() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.focusNode.requestFocus();
      _find.selection = TextSelection(baseOffset: 0, extentOffset: _find.text.length);
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = widget.look.colors;
    final k = widget.look.k;
    final touch = UiScale.touchOf(context);
    // 觸控端抬升字級與熱區（≥34px），滑鼠端維持緊湊排版。
    final base = (touch ? 13.0 : 14.0) * k;
    final small = touch ? 12.0 : base * 0.7;
    final label = touch ? 11.6 : base * 0.8;
    final fg = colors.codeFg;
    final query = widget.query;
    final shortcuts = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
      const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _focusFind,
      const SingleActivator(LogicalKeyboardKey.keyF, control: true): _focusFind,
      const SingleActivator(LogicalKeyboardKey.keyG, meta: true): widget.onNext,
      const SingleActivator(LogicalKeyboardKey.keyG, control: true): widget.onNext,
      const SingleActivator(LogicalKeyboardKey.keyG, meta: true, shift: true): widget.onPrevious,
      const SingleActivator(LogicalKeyboardKey.keyG, control: true, shift: true): widget.onPrevious,
      const SingleActivator(LogicalKeyboardKey.f3): widget.onNext,
      const SingleActivator(LogicalKeyboardKey.f3, shift: true): widget.onPrevious,
    };
    Widget gap(Widget child, double size) => Padding(
      padding: EdgeInsets.fromLTRB(0, touch ? 3 : size * 0.2, touch ? 6 : size * 0.6, touch ? 3 : size * 0.2),
      child: child,
    );
    final rows = <Widget>[
      gap(
        _Field(
          controller: _find,
          focusNode: widget.focusNode,
          placeholder: '查找',
          size: small,
          k: k,
          touch: touch,
          colors: colors,
          onChanged: (text) => widget.onQuery(query.copyWith(search: text)),
          onSubmit: () => HardwareKeyboard.instance.isShiftPressed ? widget.onPrevious() : widget.onNext(),
        ),
        small,
      ),
      gap(_Button(label: '上一个', size: small, k: k, touch: touch, colors: colors, onTap: widget.onPrevious), small),
      gap(_Button(label: '下一个', size: small, k: k, touch: touch, colors: colors, onTap: widget.onNext), small),
      gap(
        _Check(
          label: '区分大小写',
          value: query.caseSensitive,
          size: label,
          k: k,
          touch: touch,
          colors: colors,
          onChanged: (value) => widget.onQuery(query.copyWith(caseSensitive: value)),
        ),
        label,
      ),
      gap(
        _Check(
          label: '正则',
          value: query.regexp,
          size: label,
          k: k,
          touch: touch,
          colors: colors,
          onChanged: (value) => widget.onQuery(query.copyWith(regexp: value)),
        ),
        label,
      ),
      gap(
        _Check(
          label: '全词',
          value: query.wholeWord,
          size: label,
          k: k,
          touch: touch,
          colors: colors,
          onChanged: (value) => widget.onQuery(query.copyWith(wholeWord: value)),
        ),
        label,
      ),
      if (!widget.readOnly) ...[
        const FractionallySizedBox(widthFactor: 1, child: SizedBox(height: 0)),
        gap(
          _Field(
            controller: _replace,
            focusNode: _replaceFocus,
            placeholder: '替换',
            size: small,
            k: k,
            touch: touch,
            colors: colors,
            onChanged: (text) => widget.onQuery(query.copyWith(replace: text)),
            onSubmit: widget.onReplace,
          ),
          small,
        ),
        gap(_Button(label: '替换', size: small, k: k, touch: touch, colors: colors, onTap: widget.onReplace), small),
        gap(_Button(label: '全部替换', size: small, k: k, touch: touch, colors: colors, onTap: widget.onReplaceAll), small),
      ],
    ];
    final closeSide = touch ? 36.0 : 26 * k;
    return RouteBackScope(
      active: true,
      onPop: widget.onClose,
      child: CallbackShortcuts(
        bindings: shortcuts,
        child: Container(
          decoration: BoxDecoration(
            color: colors.codeBg,
            border: Border(
              top: BorderSide(color: colors.codeBorder, width: k),
            ),
          ),
          child: Stack(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(
                  (touch ? 8 : 6) * k,
                  (touch ? 6 : 4) * k,
                  closeSide + (touch ? 6 : 4) * k,
                  (touch ? 6 : 4) * k,
                ),
                child: Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: rows),
              ),
              Positioned(
                top: (touch ? 3 : 2) * k,
                right: (touch ? 4 : 2) * k,
                child: TouchHitPad(
                  enabled: touch,
                  minWidth: 38,
                  minHeight: 38,
                  child: FocusTap(
                    onTap: widget.onClose,
                    radius: TapSizes.radiusSm * k,
                    unit: k,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: '关闭查找',
                      onTap: widget.onClose,
                      excludeSemantics: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.onClose,
                        child: SizedBox(
                          width: closeSide,
                          height: closeSide,
                          child: Center(
                            child: TapIconView(TapIcon.x, size: (touch ? 16 : 14) * k, color: fg),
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

/// 搜尋輸入框：跟隨主題底色與邊框，避免淺色或暖炭主題下對比不足。
class _Field extends StatelessWidget {
  const _Field({
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    required this.size,
    required this.k,
    required this.touch,
    required this.colors,
    required this.onChanged,
    required this.onSubmit,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final double size;
  final double k;
  final bool touch;
  final TapColors colors;
  final ValueChanged<String> onChanged;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    final line = size * 1.5;
    final color = colors.codeFg;
    final height = touch ? math.max(34.0, line + 10) : line + size * 0.4 + 2 * k;
    return Semantics(
      label: placeholder,
      textField: true,
      child: SizedBox(
        width: touch ? 148.0 : size / 9.8 * 111.8,
        height: height,
        child: CupertinoTextField(
          cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
          controller: controller,
          focusNode: focusNode,
          placeholder: placeholder,
          placeholderStyle: TapText.sans(size, height: line, color: colors.mutedFg),
          style: TapText.sans(size, height: line, color: color),
          padding: EdgeInsets.symmetric(horizontal: touch ? 8.0 : size * 0.5, vertical: touch ? 6.0 : size * 0.2),
          decoration: BoxDecoration(
            color: colors.bg,
            border: Border.all(color: colors.borderStrong, width: k),
            borderRadius: BorderRadius.circular((touch ? TapSizes.radiusSm : TapSizes.radiusXs) * k),
          ),
          cursorColor: colors.brand,
          autocorrect: false,
          enableSuggestions: platformEnableSuggestions(),
          smartDashesType: SmartDashesType.disabled,
          smartQuotesType: SmartQuotesType.disabled,
          onChanged: onChanged,
          onSubmitted: (_) {
            onSubmit();
            focusNode.requestFocus();
          },
        ),
      ),
    );
  }
}

/// 搜尋列按鈕：跟隨主題表面色、細邊框與圓角，觸控端確保 ≥34px 命中熱區。
class _Button extends StatelessWidget {
  const _Button({
    required this.label,
    required this.size,
    required this.k,
    required this.touch,
    required this.colors,
    required this.onTap,
  });

  final String label;
  final double size;
  final double k;
  final bool touch;
  final TapColors colors;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => TouchHitPad(
    enabled: touch,
    minWidth: 36,
    minHeight: 36,
    child: FocusTap(
      onTap: onTap,
      radius: (touch ? TapSizes.radiusSm : TapSizes.radiusXs) * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: touch ? 34.0 : 0),
            alignment: Alignment.center,
            padding: EdgeInsets.symmetric(horizontal: touch ? 10.0 : size, vertical: touch ? 0 : size * 0.2),
            decoration: BoxDecoration(
              color: colors.surface,
              border: Border.all(color: colors.borderStrong, width: k),
              borderRadius: BorderRadius.circular((touch ? TapSizes.radiusSm : TapSizes.radiusXs) * k),
            ),
            child: Text(
              label,
              style: TapText.sans(size, height: size * 1.5, color: colors.codeFg),
            ),
          ),
        ),
      ),
    ),
  );
}

/// 勾選的記號。
class _CheckMark extends CustomPainter {
  const _CheckMark(this.k, this.color);

  final double k;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(size.width * 0.22, size.height * 0.52)
      ..lineTo(size.width * 0.42, size.height * 0.72)
      ..lineTo(size.width * 0.78, size.height * 0.3);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6 * k
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_CheckMark old) => old.k != k || old.color != color;
}

/// 核取方塊加字：觸控端拉高點擊高度至 34px。
class _Check extends StatelessWidget {
  const _Check({
    required this.label,
    required this.value,
    required this.size,
    required this.k,
    required this.touch,
    required this.colors,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final double size;
  final double k;
  final bool touch;
  final TapColors colors;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => TouchHitPad(
    enabled: touch,
    minWidth: 36,
    minHeight: 36,
    child: FocusTap(
      onTap: () => onChanged(!value),
      radius: TapSizes.radiusXs * k,
      unit: k,
      child: Semantics(
        container: true,
        checked: value,
        label: label,
        onTap: () => onChanged(!value),
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => onChanged(!value),
          child: Container(
            constraints: BoxConstraints(minHeight: touch ? 34.0 : 0),
            padding: EdgeInsets.symmetric(horizontal: touch ? 4.0 : 0),
            alignment: Alignment.center,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: (touch ? 15.0 : 13.0) * k,
                  height: (touch ? 15.0 : 13.0) * k,
                  margin: EdgeInsets.only(right: touch ? 5.0 : size * 0.2),
                  decoration: BoxDecoration(
                    color: value ? colors.brandFill : colors.bg,
                    border: Border.all(color: value ? colors.brandFill : colors.borderStrong, width: k),
                    borderRadius: BorderRadius.circular(3 * k),
                  ),
                  child: value ? CustomPaint(painter: _CheckMark(k, colors.brandFg)) : null,
                ),
                Text(
                  label,
                  style: TapText.sans(size, height: size * 1.5, color: colors.codeFg),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
