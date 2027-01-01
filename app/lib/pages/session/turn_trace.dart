// 一輪工作在對話裡的樣子：平常是一行小字（读 2　搜 1　改 1　运行 1　14m 0s），點了展開成一塊淡底的逐條記錄。這裡只管那一行
// 與外面的那一塊；步驟是連續的清單，密度優先，字與列高都比正文小一號。每一列由對話頁（conversation.dart）放進來。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../logic/transcript.dart' show duration;
import '../../theme/theme.dart';
import '../../ui/code_tones.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/outset.dart';
import '../../ui/title_tip.dart';
import '../../ui/turning_arc.dart';
import '../../ui/ui_scale.dart';
import 'turn_outcome.dart' show CodaLink, codaText;

/// 步驟那一行的小字：說明灰，跟展開後每一列的字同一級，數字等寬（用時一秒一跳時後面的字不動）。
TextStyle traceText(BuildContext context, {Color? color, FontWeight weight = FontWeight.w400}) => TapText.sans(
  10.6786,
  height: 14.4161,
  weight: weight,
  color: color ?? TapTheme.colorsOf(context).mutedFg,
).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

/// 那一行裡的對象（命令、路徑）：等寬字，比說明深。
TextStyle traceCode(BuildContext context) =>
    TapText.mono(10.2143, height: 13.7893, color: TapTheme.colorsOf(context).fg2);

/// 步驟那一行多高：電腦 22；手機 28，步驟是連續的清單，密度優先，整行都點得到。
double _lineHeight(BuildContext context) => UiScale.touchOf(context) ? 28 : 22 * cssPx(context);

/// 一輪（或其中一段）步驟的那一行：滑過是淡灰底，點了展開、收起。往左右各多出 8，淡灰底才不會貼著字。
class TraceHead extends StatefulWidget {
  const TraceHead({
    super.key,
    required this.open,
    required this.onToggle,
    required this.label,
    required this.children,
    this.live = false,
    this.tip = '',
  });

  final bool open;
  final VoidCallback onToggle;

  /// 讀屏讀的整句（畫面上只有縮寫的類別與數字）。
  final String label;

  /// 還在進行：前面是轉動的圓弧，箭頭移到後面。
  final bool live;

  /// 滑鼠停住時浮出的說明（模型、步驟數、增減行數）。
  final String tip;

  /// 這一行的幾段。還在進行時第一段是目前的動作，放不下時省略它；做完的放不下時折行，類別全部看得到。
  final List<Widget> children;

  @override
  State<TraceHead> createState() => _TraceHeadState();
}

class _TraceHeadState extends State<TraceHead> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final chevron = AnimatedRotation(
      turns: widget.open ? 0.25 : 0,
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : TapMotion.fast,
      curve: tapEase,
      child: TapIconView(TapIcon.chevronRight, size: 12 * k, stroke: 2, color: _hover ? c.fg : c.mutedFg),
    );
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.live) TurningArc(size: 12 * k) else chevron,
        SizedBox(width: (widget.live ? 7 : 5) * k),
        if (widget.live) ...[
          for (final (index, child) in widget.children.indexed)
            if (index == 0) Flexible(child: child) else ...[SizedBox(width: 9 * k), child],
          SizedBox(width: 5 * k),
          chevron,
        ] else
          Flexible(
            child: Wrap(spacing: 9 * k, children: widget.children),
          ),
      ],
    );
    return Align(
      alignment: Alignment.centerLeft,
      heightFactor: 1,
      child: Outset(
        left: 8 * k,
        child: TitleTip(
          // 展開後同樣的內容就在下面，不再浮出來蓋住第一列。
          message: widget.open ? '' : widget.tip,
          child: FocusTap(
            onTap: widget.onToggle,
            radius: TapSizes.radiusXs * 6 / 5,
            child: Semantics(
              container: true,
              button: true,
              expanded: widget.open,
              label: widget.label,
              // 底下的語意都收掉了，點擊要自己給：讀屏與網頁版的語意層送的是這個動作。
              onTap: widget.onToggle,
              excludeSemantics: true,
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                onEnter: (_) => setState(() => _hover = true),
                onExit: (_) => setState(() => _hover = false),
                child: NoSelectTap(
                  onTap: widget.onToggle,
                  child: AnimatedContainer(
                    duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : TapMotion.fast,
                    constraints: BoxConstraints(minHeight: _lineHeight(context)),
                    padding: EdgeInsets.symmetric(horizontal: 8 * k),
                    decoration: BoxDecoration(
                      color: _hover && !touch ? c.muted : c.muted.withValues(alpha: 0),
                      borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5),
                    ),
                    child: row,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 正在進行、還沒有步驟可以展開時的那一行（剛送出、正在寫回覆、等子代理）：樣子同 [TraceHead]，不能點。
class DoingLine extends StatelessWidget {
  const DoingLine({super.key, required this.label, required this.children});

  final String label;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Semantics(
      container: true,
      label: label,
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: _lineHeight(context)),
        child: Row(
          children: [
            TurningArc(size: 12 * k),
            SizedBox(width: 7 * k),
            for (final (index, child) in children.indexed)
              if (index == 0) Flexible(child: child) else ...[SizedBox(width: 9 * k), child],
          ],
        ),
      ),
    );
  }
}

/// 「下一个待处理：<会话标题>」：剛處理完一個，接著去下一個，不必回到會話欄找。前面的琥珀圓點跟會話欄裡等你處理的同色。
class NextWaitingLine extends StatelessWidget {
  const NextWaitingLine({super.key, required this.title, required this.onTap});

  final String title;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Align(
      alignment: Alignment.centerLeft,
      heightFactor: 1,
      child: Padding(
        padding: EdgeInsets.only(top: UiScale.touchOf(context) ? 1 : 6 * k),
        child: Outset(
          left: 6 * k,
          child: CodaLink(
            label: '下一个待处理：$title',
            onTap: onTap,
            builder: (context, color) => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 7 * k,
                  height: 7 * k,
                  decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                ),
                SizedBox(width: 7 * k),
                Flexible(
                  child: Text(
                    '下一个待处理：$title',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: codaText(context, color: color),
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

/// 逐條記錄的那一塊：淡底、細邊，左緣對準上方 [TraceHead] 圖示的中心（`6 * k`）、右緣維持往外伸出 [chatOutset]，
/// 裡面左側不再加外伸補償內距，使整塊記錄位於標題列的下一層。
class TracePanel extends StatelessWidget {
  const TracePanel({super.key, this.running = false, required this.child});

  /// 裡面有還在執行的步驟：左邊是一條 3px 的強調色。
  final bool running;

  /// 步驟清單，每一列自己左右各有 6 的內距。
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final out = chatOutset(context);
    final vert = UiScale.mobileOf(context) ? 4.0 : 5.0;
    return Outset(
      left: 0,
      right: out,
      child: Container(
        margin: EdgeInsets.fromLTRB(6 * k, 4, 0, 2),
        decoration: BoxDecoration(
          color: sunkOf(c),
          border: Border.all(color: c.border),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd, 1)),
          child: Stack(
            fit: StackFit.passthrough,
            children: [
              // 左側只留 3px 色條避讓（每一列自身另有 6 的左內距），右緣扣掉每一列的 6 與 1px 的邊以維持原留白。
              Padding(padding: EdgeInsets.fromLTRB(3 * k, vert, out - 7, vert), child: child),
              if (running)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: 3 * k,
                  child: IgnorePointer(child: ColoredBox(color: c.brand)),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 從 [since] 到 [now] 已經過的整秒用時文字（0 秒起，按整秒進位，不提前在半秒處進位，首秒內顯示 `0s` 而非小數秒）。
String liveElapsedText(int since, int now) {
  final spent = now - since;
  final wholeSecondsMs = ((spent < 0 ? 0 : (spent > 0x10000000000000 ? 0x10000000000000 : spent)) ~/ 1000) * 1000;
  return duration(wholeSecondsMs);
}

/// 距離 [since] 的下一個整秒進位還差多久：讓同一輪的工作膠囊與對話最後一行在同一毫秒同步跳秒。
Duration nextLiveElapsedTick(int since, int now) {
  final spent = now - since;
  if (spent < 0) {
    final rem = (-spent) % 1000;
    return Duration(milliseconds: rem == 0 ? 1000 : rem);
  }
  return Duration(milliseconds: 1000 - (spent % 1000));
}

/// 從 [since] 起過了多久，每秒對齊整秒進位更新一次。不到一秒、或時間對不上（超過一天）時不寫。
class TraceElapsed extends StatefulWidget {
  const TraceElapsed({super.key, required this.since, required this.builder});

  final int since;
  final Widget Function(BuildContext context, String text) builder;

  @override
  State<TraceElapsed> createState() => _TraceElapsedState();
}

class _TraceElapsedState extends State<TraceElapsed> {
  Timer? _timer;

  void _scheduleNext() {
    _timer?.cancel();
    _timer = null;
    final now = clock.now().millisecondsSinceEpoch;
    if (now - widget.since >= 86400000) return;
    _timer = Timer(nextLiveElapsedTick(widget.since, now), () {
      if (!mounted) return;
      setState(() {});
      _scheduleNext();
    });
  }

  @override
  void initState() {
    super.initState();
    _scheduleNext();
  }

  @override
  void didUpdateWidget(covariant TraceElapsed oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.since != widget.since) _scheduleNext();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = clock.now().millisecondsSinceEpoch;
    final spent = now - widget.since;
    if (spent < 1000 || spent >= 86400000) return const SizedBox.shrink();
    return widget.builder(context, liveElapsedText(widget.since, now));
  }
}
