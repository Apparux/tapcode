// 一輪做完的成果（「这一轮的成果」）：有改檔案或跑過測試的那一輪，在最後的回覆下面放一張輕量的摘要——標題是測試結論
// （跟交付卡同一套：照測試命令分套，有一套沒過就是未通過），下面一行改了幾個檔案（+行 −行）。點了打開交付卡，
// 「改动」直接看這一輪的 diff。資料來自 logic/turn_result.dart 的 roundOutcome。
// 對應 web/src/TurnOutcome.tsx 與 styles.css 的 .turn-outcome：手機（觸控或窄螢幕，touch 為 true，含 .is-touch 的覆寫）與
// 滑鼠的排法（右邊的「›」、單行標題、「查看改动」32 高、滑過時框與光暈深一點）。字級照觸控的數寫（標題 13、統計 11.6071、
// 「改动」12.0714），固定的 CSS 像素在滑鼠操作時乘 desktopPx。
//
// 跟網頁端的差別：手機上不做 hover（iOS 點過以後 :hover 會一直留著，網頁端的觸控覆寫只把框線改回去，陰影還是 hover 的那組），
// 那是瀏覽器的行為，不是設計；這裡按下時只照 :active 淡一下（卡片 0.7、「改动」換深一點的底）。
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../logic/turn_result.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/ui_scale.dart';

/// 測試那一段怎麼寫：只有一套時寫個數，好幾套時寫套數；沒跑測試寫未驗證。
String outcomeTests(RoundOutcome outcome) {
  final RoundOutcome(:tests, :suites, :failing, :counts) = outcome;
  if (tests == TestStatus.pass) {
    return (counts?.passed ?? 0) != 0
        ? '${counts!.passed} 个测试通过'
        : suites > 1
        ? '$suites 套测试通过'
        : '测试通过';
  }
  if (tests == TestStatus.fail) {
    return suites > 1
        ? '$failing/$suites 套测试未通过'
        : (counts?.failed ?? 0) != 0
        ? '${counts!.failed} 个测试未通过'
        : '测试未通过';
  }
  if (tests == TestStatus.running) return '测试没有跑完';
  return '未验证（没有跑测试）';
}

/// 卡片的色調（`.turn-outcome.is-<tone>`）：照測試的結論。
enum _Tone { pass, fail, running, plain }

class TurnOutcome extends StatefulWidget {
  const TurnOutcome({super.key, required this.outcome, required this.onOpen, this.onChanges, this.touch = true});

  final RoundOutcome outcome;

  /// 點卡片：打開這一輪的交付卡。
  final VoidCallback onOpen;

  /// 「改动」：看這一輪的 diff；沒改檔案（或看不了改動）時不給，就沒有這顆按鈕。
  final VoidCallback? onChanges;

  /// 手機（觸控或窄螢幕，`.turn-outcome.is-touch`）的排法；滑鼠操作時是 false。
  final bool touch;

  @override
  State<TurnOutcome> createState() => _TurnOutcomeState();
}

class _TurnOutcomeState extends State<TurnOutcome> {
  var _down = false;

  /// 滑鼠停在卡片上（`.turn-outcome:has(.turn-outcome-main:hover)`）：框與光暈深一點，右箭頭亮起來往右挪 2。
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final outcome = widget.outcome;
    final touch = widget.touch;
    // 固定的 CSS 像素在滑鼠操作時乘 desktopPx（字級跟著介面大小，照觸控的數寫）。
    final px = touch ? 1.0 : desktopPx;
    final hover = _hover && !touch;
    final tone = switch (outcome.tests) {
      TestStatus.fail => _Tone.fail,
      TestStatus.pass => _Tone.pass,
      TestStatus.running => _Tone.running,
      TestStatus.none => _Tone.plain,
    };
    final color = switch (tone) {
      _Tone.pass => c.success,
      _Tone.fail => c.destructive,
      _ => c.mutedFg,
    };
    // 未驗證、沒跑完：中性的灰，不假裝有結論（實心的淡灰底、只有第一層陰影，徽章是白底灰框）。
    final neutral = tone == _Tone.plain || tone == _Tone.running;
    final tests = outcomeTests(outcome);
    final files = outcome.files > 0 ? '${outcome.files} 个文件 +${outcome.added} −${outcome.removed}' : '';
    final badge = Container(
      width: 36 * px,
      height: 36 * px,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: neutral ? c.bg : mix(color, 0.14, c.bg, space: MixSpace.oklab),
        // 網頁端是 inset 的 1px 陰影：畫在底色上面、框的裡面，跟往內畫的框一樣。
        border: Border.all(
          color: neutral ? c.border : mix(color, 0.2, _clear, space: MixSpace.oklab),
          width: px,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * 1.2 * px),
      ),
      child: switch (tone) {
        _Tone.pass => TapIconView(TapIcon.circleCheck, size: 18 * px, stroke: 2, color: color),
        _Tone.fail => TapIconView(TapIcon.circleX, size: 18 * px, stroke: 2, color: color),
        _Tone.running => _Spin(
          child: TapIconView(TapIcon.loaderCircle, size: 18 * px, stroke: 2, color: color),
        ),
        _Tone.plain => TapIconView(TapIcon.circleDashed, size: 18 * px, color: color),
      },
    );
    final stats = TapText.sans(
      11.6071,
      height: 16.25,
      color: c.mutedFg,
    ).copyWith(leadingDistribution: TextLeadingDistribution.even, fontFeatures: const [FontFeature.tabularFigures()]);
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 標題是結論，手機上卡片窄時最多兩行（電腦一行，放不下時截斷）；只跑了測試、沒改檔案時只有這一行。
        Text(
          tests,
          maxLines: touch ? 2 : 1,
          softWrap: touch,
          overflow: TextOverflow.ellipsis,
          style: TapText.sans(
            13,
            height: 16.9,
            weight: FontWeight.w600,
            color: c.fg,
            letterSpacing: -0.065,
          ).copyWith(leadingDistribution: TextLeadingDistribution.even),
        ),
        if (outcome.files > 0) ...[
          SizedBox(height: 4 * px),
          Wrap(
            spacing: 5 * px,
            runSpacing: 2 * px,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Opacity(
                    opacity: 0.8,
                    child: TapIconView(TapIcon.filePen, size: 13 * px, color: c.mutedFg),
                  ),
                  SizedBox(width: 5 * px),
                  Text('${outcome.files} 个文件', style: stats),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '+${outcome.added}',
                    style: stats.copyWith(color: c.success, fontWeight: tapWeight(FontWeight.w500)),
                  ),
                  SizedBox(width: 4 * px),
                  Text(
                    '−${outcome.removed}',
                    style: stats.copyWith(color: c.destructive, fontWeight: tapWeight(FontWeight.w500)),
                  ),
                ],
              ),
            ],
          ),
        ],
      ],
    );
    final main = FocusTap(
      onTap: widget.onOpen,
      radius: TapSizes.radiusLg * 1.1 * px,
      unit: px,
      ring: RingStyle(offset: 1, color: c.ring),
      child: Semantics(
        button: true,
        label: '打开交付卡：${[tests, files].where((part) => part.isNotEmpty).join('，')}',
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: touch ? null : (_) => setState(() => _hover = true),
          onExit: touch ? null : (_) => setState(() => _hover = false),
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTapDown: touch ? (_) => setState(() => _down = true) : null,
            onTapCancel: touch ? () => setState(() => _down = false) : null,
            onTapUp: touch ? (_) => setState(() => _down = false) : null,
            onTap: widget.onOpen,
            // 手機上按下時淡一下，不留底色（`.turn-outcome.is-touch .turn-outcome-main:active`，沒有過渡）。
            child: Opacity(
              opacity: _down && touch ? 0.7 : 1,
              child: ConstrainedBox(
                // 手機上至少 56 高（`.turn-outcome.is-touch .turn-outcome-main`）；電腦照內容（徽章 36 加上下 8，52）。
                constraints: BoxConstraints(minHeight: touch ? 56 : 0),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(8 * px, 8 * px, 6 * px, 8 * px),
                  child: Row(
                    children: [
                      badge,
                      SizedBox(width: 12 * px),
                      Expanded(child: text),
                      // 電腦上右邊一個「›」（手機藏起來）：平常淡一點，滑過時亮起來、往右挪 2。
                      if (!touch) ...[
                        SizedBox(width: 12 * px),
                        AnimatedSlide(
                          offset: Offset(hover ? 2 / 16 : 0, 0),
                          duration: TapMotion.normal,
                          curve: tapEase,
                          child: AnimatedOpacity(
                            opacity: hover ? 1 : 0.7,
                            duration: TapMotion.fast,
                            child: TapIconView(TapIcon.chevronRight, size: 16 * px, color: c.mutedFg),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: '这一轮的成果',
      child: AnimatedContainer(
        duration: TapMotion.normal,
        curve: tapEase,
        // 框線 1 加內距 4 6 4 4（Container 會把框線的寬度算進內距，跟 CSS 一樣）。
        padding: EdgeInsets.fromLTRB(4 * px, 4 * px, 6 * px, 4 * px),
        decoration: BoxDecoration(
          color: neutral ? mix(c.muted, 0.45, c.bg, space: MixSpace.oklab) : null,
          gradient: neutral
              ? null
              : _CssGradient.of(120, [
                  (mix(color, 0.09, c.bg, space: MixSpace.oklab), 0),
                  (mix(color, 0.03, c.bg, space: MixSpace.oklab), 0.45),
                  (c.bg, 1),
                ], inset: px),
          border: Border.all(
            color: mix(color, hover ? 0.38 : 0.22, c.border, space: MixSpace.oklab),
            width: px,
          ),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * 1.3 * px),
          boxShadow: hover
              ? [
                  ...scaledShadows(theme.shadows.shadowFloat, px),
                  BoxShadow(
                    color: mix(color, 0.65, _clear, space: MixSpace.oklab),
                    offset: Offset(0, 12 * px),
                    blurRadius: 21.65 * px,
                    spreadRadius: -14 * px,
                  ),
                ]
              : [
                  if (theme.shadows.shadowFloat.isNotEmpty) theme.shadows.shadowFloat.first.scale(px),
                  if (!neutral)
                    BoxShadow(
                      color: mix(color, 0.55, _clear, space: MixSpace.oklab),
                      offset: Offset(0, 8 * px),
                      blurRadius: 16.45 * px,
                      spreadRadius: -14 * px,
                    ),
                ],
        ),
        child: Row(
          children: [
            Expanded(child: main),
            if (widget.onChanges != null) ...[
              SizedBox(width: 4 * px),
              _ChangesButton(onTap: widget.onChanges!, touch: touch),
            ],
          ],
        ),
      ),
    );
  }
}

const _clear = Color(0x00000000);

/// 「改动」（`.turn-outcome-diff`）：品牌色的膠囊鍵，跟卡片本身（打開交付卡）分開。手機上 40 高、寫短一點（「改动」，
/// 卡片窄）；電腦 32 高、寫「查看改动」，滑過時底色與框深一點。
class _ChangesButton extends StatefulWidget {
  const _ChangesButton({required this.onTap, required this.touch});

  final VoidCallback onTap;
  final bool touch;

  @override
  State<_ChangesButton> createState() => _ChangesButtonState();
}

class _ChangesButtonState extends State<_ChangesButton> {
  var _down = false;
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = widget.touch;
    final px = touch ? 1.0 : desktopPx;
    final hover = _hover && !touch;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusPill,
      unit: px,
      ring: RingStyle(offset: 1, color: c.ring),
      onPress: touch ? (down) => setState(() => _down = down) : null,
      child: Semantics(
        button: true,
        label: '查看改动',
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: touch ? null : (_) => setState(() => _hover = true),
          onExit: touch ? null : (_) => setState(() => _hover = false),
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTapDown: touch ? (_) => setState(() => _down = true) : null,
            onTapCancel: touch ? () => setState(() => _down = false) : null,
            onTapUp: touch ? (_) => setState(() => _down = false) : null,
            onTap: widget.onTap,
            // 按下時（手機）、滑過時（電腦）底色深一點（10% → 18%、16%），150ms 過渡。
            child: AnimatedContainer(
              duration: TapMotion.fast,
              height: (touch ? 40 : 32) * px,
              // 網頁端左右留 12（電腦是左 11 右 13），外框是 inset 的陰影、不佔位置；這裡的框線佔 1（Container 算進內距），
              // 所以各少 1。
              padding: touch ? const EdgeInsets.symmetric(horizontal: 11) : EdgeInsets.fromLTRB(10 * px, 0, 12 * px, 0),
              decoration: BoxDecoration(
                color: mix(
                  c.brand,
                  _down
                      ? 0.18
                      : hover
                      ? 0.16
                      : 0.10,
                  c.bg,
                  space: MixSpace.oklab,
                ),
                border: Border.all(
                  color: mix(c.brand, hover ? 0.26 : 0.16, _clear, space: MixSpace.oklab),
                  width: px,
                ),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TapIconView(TapIcon.fileDiff, size: (touch ? 16 : 15) * px, color: c.brand),
                  SizedBox(width: 6 * px),
                  Text(
                    touch ? '改动' : '查看改动',
                    style: TapText.sans(
                      12.0714,
                      height: 18.1071,
                      weight: FontWeight.w500,
                      color: c.brand,
                    ).copyWith(leadingDistribution: TextLeadingDistribution.even),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 沒跑完時徽章裡的圖示一直轉（`animation: spin 1s linear infinite`）。
class _Spin extends StatefulWidget {
  const _Spin({required this.child});

  final Widget child;

  @override
  State<_Spin> createState() => _SpinState();
}

class _SpinState extends State<_Spin> with SingleTickerProviderStateMixin {
  late final _turn = AnimationController(vsync: this, duration: const Duration(seconds: 1))..repeat();

  @override
  void dispose() {
    _turn.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotationTransition(turns: _turn, child: widget.child);
}

/// CSS 的 `linear-gradient(<角度>, …)`：Flutter 的 LinearGradient 照方框的比例對應起點與終點，長方形上的角度會跑掉；
/// 這裡照 CSS 的算法，漸層線穿過中心、長度是 |w·sin θ| + |h·cos θ|。
/// - 網頁端的顏色停駐點有 oklab 的顏色（color-mix 的結果），瀏覽器照 CSS Color 4 在 Oklab 裡內插；Flutter 只會在 sRGB
///   裡內插，所以每一段再切成幾個小段，各點的顏色用 mix() 在 Oklab 裡算。
/// - 背景的大小照 padding box（background-origin 的預設），所以 `inset` 傳框線的寬度。
class _CssGradient extends LinearGradient {
  const _CssGradient._({required this.angle, required this.inset, required super.colors, required super.stops});

  factory _CssGradient.of(double angle, List<(Color, double)> points, {double inset = 0}) {
    const steps = 8;
    final colors = <Color>[];
    final stops = <double>[];
    for (var index = 0; index < points.length - 1; index++) {
      final (from, start) = points[index];
      final (to, end) = points[index + 1];
      for (var step = 0; step < steps; step++) {
        final t = step / steps;
        colors.add(mix(to, t, from, space: MixSpace.oklab));
        stops.add(start + (end - start) * t);
      }
    }
    colors.add(points.last.$1);
    stops.add(points.last.$2);
    return _CssGradient._(angle: angle, inset: inset, colors: colors, stops: stops);
  }

  final double angle;
  final double inset;

  @override
  Shader createShader(Rect rect, {TextDirection? textDirection}) {
    final box = rect.deflate(inset);
    final radians = angle * math.pi / 180;
    final direction = Offset(math.sin(radians), -math.cos(radians));
    final half = (box.width * math.sin(radians).abs() + box.height * math.cos(radians).abs()) / 2;
    return ui.Gradient.linear(box.center - direction * half, box.center + direction * half, colors, stops);
  }

  @override
  bool operator ==(Object other) =>
      other is _CssGradient && other.angle == angle && other.inset == inset && super == other;

  @override
  int get hashCode => Object.hash(angle, inset, super.hashCode);
}
