// 設定 → Agent 的版本、安裝、程序路徑、命令、添加與檢測共用的小零件（對應 web/src/agents.css 與 styles.css 的同名樣式）：
// 字的樣式（`calc(N * var(--u))`）、版本與安裝那一種外框（`.agent-version`、`.agent-install`）、結果的那一行
// （`.agent-note`：好了是綠的一行，失敗的可以展開看輸出）、讀取中的一行（`.agent-loading`）、路徑清單的一項與它的編輯區
// （`.agent-paths > li`、`.agent-path-row`、`.agent-path-edit`）、標籤在左的欄位（`.agent-field`）、名稱的第一個字當圖示
// （`.agent-mark`）、範本的一張卡（`.preset-card`）。數字照網頁端手機版量的（app/tool/spec/agent-sub3.mjs）：字級照觸控
// 的介面大小（`--u` 是 13/14）寫，網頁端寫死的 CSS 像素乘 [cssPx]。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/form.dart' show cssPx, lineStrut;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/ui_scale.dart';
import '../../platform/text_input.dart';
import 'parts.dart' show CardFrame, setX;

/// `--u`：觸控的介面大小是 13，網頁端的字級照 14 寫。
const _u = 13 / 14;

/// 內文字：`font-size: calc([css] * var(--u))`、行高 [line] 倍。
TextStyle uSans(double css, {double line = 1.5, FontWeight weight = FontWeight.w400, Color? color}) =>
    TapText.sans(css * _u, height: css * _u * line, weight: weight, color: color);

/// 等寬字：同上。
TextStyle uMono(double css, {double line = 1.5, FontWeight weight = FontWeight.w400, Color? color}) =>
    TapText.mono(css * _u, height: css * _u * line, weight: weight, color: color);

/// 版本、安裝那一種外框（`.agent-version`、`.agent-install`）：內距 12／`--set-x`、1 的框、圓角 12、頁面底色。
class AgentBox extends StatelessWidget {
  const AgentBox({super.key, required this.children, this.borderColor, this.gap = 0});

  final List<Widget> children;

  /// 有新版本時換成帶品牌色的框。
  final Color? borderColor;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(vertical: 12 * k, horizontal: setX * k),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border.all(color: borderColor ?? c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ).shadowed(theme.shadows.cardShadow, theme.shadows.cardInset, scale: k),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: gap * k, children: children),
    );
  }
}

/// 圖示加一行字（`.agent-note.is-ok`、版本那一行後面的狀態）：圖示對著第一行。
class IconLine extends StatelessWidget {
  const IconLine({
    super.key,
    required this.text,
    required this.style,
    this.icon,
    this.spin = false,
    this.iconSize = 14,
    this.gap = 6,
    this.live = false,
    this.shrink = false,
  });

  final String text;
  final TextStyle style;
  final TapIcon? icon;

  /// 轉圈（`LoaderCircle`）代替圖示。
  final bool spin;
  final double iconSize;
  final double gap;

  /// 會念出來的狀態（`role="status"`、`role="alert"`）。
  final bool live;

  /// 只佔內容的寬（排在一行裡的狀態）。
  final bool shrink;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final color = style.color!;
    final line = style.fontSize! * style.height!;
    final mark = SizedBox(
      height: line,
      child: Center(
        child: spin ? Spinner(size: iconSize * k, color: color) : TapIconView(icon!, size: iconSize * k, color: color),
      ),
    );
    final label = Text(text, style: style);
    return Semantics(
      liveRegion: live,
      child: Row(
        mainAxisSize: shrink ? MainAxisSize.min : MainAxisSize.max,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: gap * k,
        children: [
          if (spin || icon != null) mark,
          if (shrink) Flexible(child: label) else Expanded(child: label),
        ],
      ),
    );
  }
}

/// 做好了的那一行（`.agent-note.is-ok`）：綠色、打勾。
class OkNote extends StatelessWidget {
  const OkNote(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return IconLine(
      text: text,
      icon: TapIcon.circleCheck,
      style: uSans(12.5, color: c.success),
      live: true,
    );
  }
}

/// 沒成功的那一行（`p.agent-note.is-failed`）：紅色、叉。網頁端這一種是 `display: block`，圖示跟字排在同一行裡。
class FailedLine extends StatelessWidget {
  const FailedLine(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = uSans(12.5, color: c.destructive);
    return Semantics(
      liveRegion: true,
      label: text,
      excludeSemantics: true,
      child: Text.rich(
        TextSpan(
          children: [
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: TapIconView(TapIcon.circleX, size: 14 * k, color: c.destructive),
            ),
            TextSpan(text: text),
          ],
        ),
        style: style,
        strutStyle: lineStrut(12.5 * _u, 1.5),
      ),
    );
  }
}

/// 沒成功、可以展開看輸出（`details.agent-note.is-failed`）：一行紅字，點了底下露出輸出（最高 220，自己捲）。
class FailedOutput extends StatefulWidget {
  const FailedOutput({super.key, required this.summary, required this.output});

  final String summary;
  final String output;

  @override
  State<FailedOutput> createState() => _FailedOutputState();
}

class _FailedOutputState extends State<FailedOutput> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FocusTap(
          onTap: () => setState(() => _open = !_open),
          unit: k,
          child: Semantics(
            container: true,
            button: true,
            expanded: _open,
            label: widget.summary,
            excludeSemantics: true,
            onTap: () => setState(() => _open = !_open),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _open = !_open),
              child: IconLine(
                text: widget.summary,
                icon: TapIcon.circleX,
                style: uSans(12.5, color: c.destructive),
                shrink: true,
              ),
            ),
          ),
        ),
        if (_open)
          Container(
            width: double.infinity,
            // 網頁端 summary 是行內的彈性盒，那一行比字高一點：量到輸出的上緣在標題的上緣下面 29.1。
            margin: EdgeInsets.only(top: 8 * k + 3.7),
            constraints: BoxConstraints(maxHeight: 220 * k),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
            child: SingleChildScrollView(
              padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: 10 * k),
              child: Text(widget.output, style: uMono(11.5, color: c.fg2)),
            ),
          ),
      ],
    );
  }
}

/// 讀取中的一行（`.agent-loading`）：轉圈、灰字。
class LoadingLine extends StatelessWidget {
  const LoadingLine(this.text, {super.key, this.live = false});

  final String text;
  final bool live;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return IconLine(
      text: text,
      spin: true,
      gap: 8,
      style: uSans(13, color: c.mutedFg),
      live: live,
    );
  }
}

/// 路徑清單（`ul.agent-paths`）裡的一項：自己是一張卡（1 的框、圓角 12），內距 9／`--set-x`。上面一列是 [text]（名稱、
/// 路徑、小字）與右邊的 [action]，[below] 是打開的編輯區（上面隔 8，裡面一項隔 8）。
class PathCard extends StatelessWidget {
  const PathCard({super.key, required this.text, this.action, this.below});

  final List<Widget> text;
  final Widget? action;
  final List<Widget>? below;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    // 外框是設定頁的卡片（掛勾 card，主題寫了照主題的底、框、圓角、陰影）。
    return CardFrame(
      padding: EdgeInsets.symmetric(vertical: 9 * k, horizontal: setX * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            spacing: 10 * k,
            children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, spacing: 2 * k, children: text),
              ),
              // `.agent-path-row > .text-button { margin-right: -8px }`：字的右緣對齊列的內距。
              if (action != null) Transform.translate(offset: Offset(8 * k, 0), child: action),
            ],
          ),
          if (below != null)
            Padding(
              padding: EdgeInsets.only(top: 8 * k),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 8 * k, children: below!),
            ),
        ],
      ),
    );
  }
}

/// 那一列右邊只有字的按鈕（`.agent-path-row > .text-button`：鉛筆 14、字 13×縮放、500）。
class PathAction extends StatelessWidget {
  const PathAction({super.key, required this.label, required this.semantics, required this.onPressed});

  final String label;

  /// 無障礙名稱（`aria-label`）。
  final String semantics;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    button: true,
    label: semantics,
    excludeSemantics: true,
    onTap: onPressed,
    child: TapTextButton(label: label, icon: TapIcon.pencil, iconSize: 14, onPressed: onPressed),
  );
}

/// 表單的按鈕列（`.inline-actions.is-end`）：靠右、放不下時換行；[leading] 靠左（`.agent-path-reset`：改回自动查找、移除…）。
class EndActions extends StatelessWidget {
  const EndActions({super.key, this.leading, required this.children});

  final Widget? leading;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final end = Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8 * k,
      runSpacing: 8 * k,
      children: children,
    );
    if (leading == null) return end;
    return Row(
      spacing: 8 * k,
      children: [
        leading!,
        Expanded(child: end),
      ],
    );
  }
}

/// 編輯區的輸入框（`.agent-path-edit input`）：最低 36 高、內距 6／10、1 的框、圓角 8；聚焦時框換成帶品牌色的、外面一圈
/// 3 的淡品牌色。
class PathInput extends StatefulWidget {
  const PathInput({
    super.key,
    required this.controller,
    required this.label,
    this.placeholder,
    this.mono = false,
    this.maxLength,
    this.autofocus = false,
    this.onSubmitted,
    this.onBlur,
  });

  final TextEditingController controller;

  /// 無障礙名稱（`aria-label`）。
  final String label;
  final String? placeholder;
  final bool mono;
  final int? maxLength;
  final bool autofocus;
  final VoidCallback? onSubmitted;

  /// 離開輸入框時（改了就存的欄位在這時存）。
  final VoidCallback? onBlur;

  @override
  State<PathInput> createState() => _PathInputState();
}

class _PathInputState extends State<PathInput> {
  final _focus = FocusNode();
  var _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      final left = _focused && !_focus.hasFocus;
      _focused = _focus.hasFocus;
      setState(() {});
      if (left && mounted) widget.onBlur?.call();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    const clear = Color(0x00000000);
    // `--field-font`：觸控時 16（iOS 不放大頁面），滑鼠操作時跟著介面大小。
    final size = UiScale.touchOf(context) ? 16.0 : 13.0;
    final style = widget.mono ? TapText.mono(size, color: c.fg) : TapText.sans(size, color: c.fg);
    final focused = _focus.hasFocus;
    return Semantics(
      container: true,
      textField: true,
      label: widget.label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _focus.requestFocus,
        child: Container(
          constraints: BoxConstraints(minHeight: 36 * k),
          alignment: Alignment.centerLeft,
          padding: EdgeInsets.symmetric(vertical: 6 * k - k, horizontal: 10 * k - k),
          // 外圈一直都在、沒聚焦時透明：聚焦時才加上會改變結構，裡面的輸入框被拆掉重建，網頁版剛拿到的焦點隨即掉回整個畫面。
          foregroundDecoration: BoxDecoration(
            border: Border.all(
              color: focused ? mix(c.brand, 0.12, clear) : clear,
              width: 3 * k,
              strokeAlign: BorderSide.strokeAlignOutside,
            ),
            borderRadius: BorderRadius.circular((TapSizes.radiusSm + 3) * k),
          ),
          decoration: BoxDecoration(
            color: c.bg,
            border: Border.all(color: focused ? mix(c.brand, 0.45, clear) : c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          ),
          child: CupertinoTextField.borderless(
            cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
            controller: widget.controller,
            focusNode: _focus,
            autofocus: widget.autofocus,
            padding: EdgeInsets.zero,
            style: style,
            placeholder: widget.placeholder,
            placeholderStyle: style.copyWith(color: c.mutedFg),
            cursorColor: c.brand,
            autocorrect: false,
            enableSuggestions: platformEnableSuggestions(),
            textCapitalization: TextCapitalization.none,
            inputFormatters: [if (widget.maxLength != null) LengthLimitingTextInputFormatter(widget.maxLength)],
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => widget.onSubmitted?.call(),
          ),
        ),
      ),
    );
  }
}

/// 標籤在左的欄位（`.agent-field`）：左邊一欄 5.5em 的標籤（12.5×縮放），右邊欄位，中間隔 10；寬度不到 520 時上下排
/// （隔 4）。[start] 是欄位不撐滿、靠左（分段選擇）。
class AgentField extends StatelessWidget {
  const AgentField({super.key, required this.label, required this.child, this.start = false});

  final String label;
  final Widget child;
  final bool start;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final name = ExcludeSemantics(
      child: Text(label, style: uSans(12.5, color: c.fg2)),
    );
    final field = start ? Align(alignment: Alignment.centerLeft, child: child) : child;
    // 網頁端照視窗的寬度分（`@media (max-width: 520px)`）。
    final narrow = MediaQuery.sizeOf(context).width / (UiScale.touchOf(context) ? 1 : desktopPx) <= 520;
    if (narrow) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 4 * k, children: [name, field]);
    }
    return Row(
      spacing: 10 * k,
      children: [
        // 5.5em：這一格的字級是介面的字級（14×縮放）。
        SizedBox(width: 5.5 * 13, child: name),
        Expanded(child: field),
      ],
    );
  }
}

/// 名稱的第一個字當圖示（`.agent-mark`）：26 見方、1.5 的框、圓角 7；[child] 是放圖示的（`.is-icon` 沒有框）。
class AgentMark extends StatelessWidget {
  const AgentMark({super.key, this.letter, this.child, this.framed = true});

  final String? letter;
  final Widget? child;
  final bool framed;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return ExcludeSemantics(
      child: Container(
        width: 26 * k,
        height: 26 * k,
        margin: EdgeInsets.only(top: k),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: framed ? Border.all(color: c.borderStrong, width: 1.5 * k) : null,
          borderRadius: BorderRadius.circular(7 * k),
        ),
        child:
            child ??
            Text(
              letter ?? '',
              style: uSans(13, weight: FontWeight.w600, color: c.fg2),
            ),
      ),
    );
  }
}

/// 範本的一張卡（`.preset-card`）：左邊圖示、中間幾行字、右邊按鈕；內距 12、1 的框、圓角 12。[dashed] 是「自定义命令」
/// 的虛線框，[faded] 是加過了的（淡一點），[borderColor] 是找到了的（帶綠色的框）。
class PresetCard extends StatelessWidget {
  const PresetCard({
    super.key,
    required this.mark,
    required this.body,
    this.action,
    this.dashed = false,
    this.faded = false,
    this.borderColor,
  });

  final Widget mark;
  final Widget body;
  final Widget? action;
  final bool dashed;
  final bool faded;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final radius = TapSizes.radiusLg * k;
    final row = Padding(
      padding: EdgeInsets.all(12 * k),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12 * k,
        children: [
          mark,
          Expanded(child: body),
          ?action,
        ],
      ),
    );
    final card = dashed
        ? CustomPaint(
            painter: _DashedBorder(color: c.border, width: k, radius: radius),
            child: Padding(
              padding: EdgeInsets.all(k),
              child: ColoredBox(color: const Color(0x00000000), child: row),
            ),
          )
        : Container(
            decoration: BoxDecoration(
              color: c.bg,
              border: Border.all(color: borderColor ?? c.border, width: k),
              borderRadius: BorderRadius.circular(radius),
            ),
            child: row,
          );
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Opacity(opacity: faded ? 0.7 : 1, child: card),
    );
  }
}

/// 卡片裡的幾行字（`.preset-text`）：一行隔 3。
class PresetText extends StatelessWidget {
  const PresetText({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) =>
      Column(crossAxisAlignment: CrossAxisAlignment.start, spacing: 3 * cssPx(context), children: children);
}

/// 卡片的第一行（`.preset-text strong`）：名稱（13.5×縮放、600）後面接灰色等寬的命令（11.5×縮放），放不下時換行。
class PresetTitle extends StatelessWidget {
  const PresetTitle({super.key, required this.name, this.command});

  final String name;
  final String? command;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.end,
      spacing: 6 * k,
      runSpacing: 2 * k,
      children: [
        Text(
          name,
          style: uSans(13.5, weight: FontWeight.w600, color: c.fg),
        ),
        if (command != null)
          Padding(
            padding: EdgeInsets.only(bottom: k),
            child: Text(command!, style: uMono(11.5, color: c.mutedFg)),
          ),
      ],
    );
  }
}

/// 虛線的圓角框（`border-style: dashed`）。
class _DashedBorder extends CustomPainter {
  _DashedBorder({required this.color, required this.width, required this.radius});

  final Color color;
  final double width;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width;
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(width / 2),
          Radius.circular(innerRadius(radius, width / 2)),
        ),
      );
    // 一段 3 倍線寬、空 3 倍線寬（瀏覽器畫 1px 的虛線大約是這個比例）。
    final dash = width * 3;
    for (final metric in path.computeMetrics()) {
      for (var at = 0.0; at < metric.length; at += dash * 2) {
        canvas.drawPath(metric.extractPath(at, at + dash), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorder old) => old.color != color || old.width != width || old.radius != radius;
}
