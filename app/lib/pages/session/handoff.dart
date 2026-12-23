// 另一台設備正在輸入時，蓋在這台變灰的輸入卡上面（web/src/Handoff.tsx、styles.css 的 .handoff）：
// 先問要不要切換到這台，點了再確認一次才接管，不會因為在這台點一下就把輸入權搶過來。
// 出現時卡片從下面浮上來（帶一點回彈），雙向箭頭左右換兩下；確認時換成兩行說明與兩個按鈕。
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/icon.dart';
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';

/// 輸入卡上的錨點：「输入权属于其他设备」的卡片對著它的正中間（[HandoffLayer]）。
class HandoffAnchor extends StatelessWidget {
  const HandoffAnchor({super.key, required this.link});

  final LayerLink link;

  @override
  Widget build(BuildContext context) => CompositedTransformTarget(link: link, child: const SizedBox.expand());
}

/// 卡片畫在會話畫面最上層、對著輸入卡的正中間（網頁端 .handoff 在輸入卡裡置中，確認的卡片比輸入卡高時上下伸出去；
/// Flutter 只點得到父元件範圍裡的東西，畫在輸入卡那一層時伸出去的「取消」「确认切换」會點不到）。
/// 放在蓋住整個會話畫面的 Stack 裡，左右照輸入區的留白 [inset]。
class HandoffLayer extends StatelessWidget {
  const HandoffLayer({
    super.key,
    required this.link,
    required this.onSwitch,
    this.onMentionMember,
    this.occupied = true,
    this.reserved = false,
    this.holderName,
    this.inset = 6,
  });

  final LayerLink link;
  final bool occupied;
  final bool reserved;

  /// 目前持有輸入權的設備名稱（若後端回報）。
  final String? holderName;
  final VoidCallback onSwitch;
  final void Function(Rect anchor)? onMentionMember;
  final double inset;

  @override
  Widget build(BuildContext context) => Positioned(
    left: 0,
    right: 0,
    top: 0,
    child: CompositedTransformFollower(
      link: link,
      showWhenUnlinked: false,
      targetAnchor: Alignment.center,
      followerAnchor: Alignment.center,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: inset),
        child: Handoff(
          onSwitch: onSwitch,
          onMentionMember: onMentionMember,
          occupied: occupied,
          reserved: reserved,
          holderName: holderName,
        ),
      ),
    ),
  );
}

class Handoff extends StatefulWidget {
  const Handoff({
    super.key,
    required this.onSwitch,
    this.onMentionMember,
    this.occupied = true,
    this.reserved = false,
    this.holderName,
    this.inline = false,
  });

  final VoidCallback onSwitch;
  final void Function(Rect anchor)? onMentionMember;
  final bool occupied;
  final bool reserved;

  /// 目前持有輸入權的設備名稱（若後端回報）。
  final String? holderName;

  /// 排在附屬終端的卡片下面（網頁端 `.shell-view > .handoff`：`position: static`、沒有內距）：不往外留 8、不撐滿上下，
  /// 只佔卡片的高、左右置中。
  final bool inline;

  @override
  State<Handoff> createState() => _HandoffState();
}

class _HandoffState extends State<Handoff> with TickerProviderStateMixin {
  var _confirming = false;
  final _confirmFocus = FocusNode(debugLabel: 'handoff-confirm');

  // 卡片浮上來：340ms、cubic-bezier(0.2, 0.9, 0.3, 1.2)，從往下 10、縮到 0.96、透明開始。
  late final _enter = AnimationController(vsync: this, duration: const Duration(milliseconds: 340))..forward();

  // 雙向箭頭：0.35 秒後左右換兩次，一次 1.1 秒（0%→30% 往左 3、65% 往右 3、回到原處）。
  late final _swap = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));

  // 確認的卡片：TapMotion.normal，從 0.97 放大、淡入。
  late final _confirm = AnimationController(vsync: this, duration: TapMotion.normal);

  @override
  void initState() {
    super.initState();
    Future<void>.delayed(const Duration(milliseconds: 350), () async {
      for (var i = 0; i < 2 && mounted; i++) {
        await _swap.forward(from: 0);
      }
    });
  }

  @override
  void dispose() {
    _confirmFocus.dispose();
    _enter.dispose();
    _swap.dispose();
    _confirm.dispose();
    super.dispose();
  }

  void _cancelConfirm() {
    if (_confirming) setState(() => _confirming = false);
  }

  KeyEventResult _confirmKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _cancelConfirm();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      widget.onSwitch();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 卡片（`.handoff-card`）：頁面底色、淡品牌色的框、浮起的陰影；主題的掛勾樣式（`[data-part="handoff-card"]`）照它換。
  Decoration _card(BuildContext context, BorderRadius radius, Color border, double k) {
    final c = TapTheme.colorsOf(context);
    final shadows = TapTheme.of(context).shadows;
    final part = PartScope.resolve(context, [const PartNode('handoff-card')]);
    if (part.isEmpty) {
      return BoxDecoration(
        color: c.panelBg,
        borderRadius: radius,
        border: Border.all(color: border, width: k),
        boxShadow: shadows.shadowOverlay,
      ).withInset(shadows.overlayInset);
    }
    return PartSurface(
      part,
      color: c.panelBg,
      radius: radius,
      border: Border.all(color: border, width: k),
      shadows: shadows.shadowOverlay,
      inset: shadows.overlayInset,
      current: c.fg,
      scale: k,
    ).decoration(context);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final border = mix(c.brand, 0.22, c.border);
    // 卡片寬 420、內距、間距、圖示是網頁端的固定 CSS 像素：滑鼠操作時乘 desktopPx（電腦上才是 420，不是 452）。
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final holder = widget.holderName?.trim();
    final hasHolder = holder != null && holder.isNotEmpty;
    final Widget card;
    if (_confirming) {
      card = TapRegion(
        onTapOutside: (_) => _cancelConfirm(),
        child: Focus(
          focusNode: _confirmFocus,
          autofocus: true,
          onKeyEvent: _confirmKey,
          child: FadeTransition(
            opacity: CurvedAnimation(parent: _confirm, curve: tapEase),
            child: ScaleTransition(
              scale: Tween(begin: 0.97, end: 1.0).animate(CurvedAnimation(parent: _confirm, curve: tapEase)),
              child: Container(
                constraints: BoxConstraints(maxWidth: 420 * k),
                padding: EdgeInsets.fromLTRB(16 * k, 12 * k, 12 * k, 10 * k),
                decoration: _card(context, BorderRadius.circular(TapSizes.radiusXl * k), border, k),
                // 不給名稱：iOS 上有名稱的元素是一整塊，裡面的「取消」「确认切换」點不到（螢幕閱讀器、照名稱點的測試）。
                child: Semantics(
                  container: true,
                  explicitChildNodes: true,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      SizedBox(
                        width: double.infinity,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '切换到这台设备输入？',
                              style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
                            ),
                            SizedBox(height: 2 * k),
                            Text(
                              widget.occupied
                                  ? (hasHolder ? '切换后，$holder 只能查看此会话。' : '切换后，其他设备只能查看此会话。')
                                  : '确认后可在当前设备输入。',
                              style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                            ),
                          ],
                        ),
                      ),
                      SizedBox(height: 10 * k),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TapButton(label: '取消', small: true, onPressed: _cancelConfirm),
                          SizedBox(width: 8 * k),
                          TapButton(label: '确认切换', small: true, primary: true, onPressed: widget.onSwitch),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    } else {
      card = Container(
        padding: EdgeInsets.fromLTRB(14 * k, 6 * k, 6 * k, 6 * k),
        decoration: _card(context, BorderRadius.circular(TapSizes.radiusPill), border, k),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedBuilder(
              animation: _swap,
              builder: (context, child) =>
                  Transform.translate(offset: Offset(_swapOffset(_swap.value) * k, 0), child: child),
              child: TapIconView(TapIcon.arrowRightLeft, size: 15 * k, color: c.brand),
            ),
            SizedBox(width: 10 * k),
            Flexible(
              child: Text(
                widget.reserved
                    ? (hasHolder ? '控制权保留在 $holder' : '控制权保留在另一台设备')
                    : widget.occupied
                    ? (hasHolder ? '输入权属于 $holder' : '输入权属于其他设备')
                    : '当前设备尚未取得输入权',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12.0714, height: 18.1071, color: c.fg2),
              ),
            ),
            SizedBox(width: 10 * k),
            if (widget.onMentionMember case final onMention?) ...[
              Builder(
                builder: (buttonContext) => TapButton(
                  label: '@成员',
                  small: true,
                  pill: true,
                  onPressed: () {
                    final box = buttonContext.findRenderObject();
                    if (box is RenderBox) {
                      onMention(box.localToGlobal(Offset.zero) & box.size);
                    }
                  },
                ),
              ),
              SizedBox(width: 6 * k),
            ],
            TapButton(
              label: '切换到这台',
              small: true,
              primary: true,
              pill: true,
              onPressed: () {
                if (!widget.occupied) {
                  widget.onSwitch();
                  return;
                }
                setState(() => _confirming = true);
                _confirm.forward(from: 0);
              },
            ),
          ],
        ),
      );
    }
    // 不給容器名稱（網頁端是 aria-label 的 group）：iOS 上有名稱的元素是一整塊，裡面的按鈕點不到。
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Padding(
        padding: EdgeInsets.all(widget.inline ? 0 : 8 * k),
        child: Center(
          heightFactor: widget.inline ? 1 : null,
          child: AnimatedBuilder(
            animation: _enter,
            builder: (context, child) {
              final t = _handoffIn.transform(_enter.value);
              return Opacity(
                opacity: _enter.value.clamp(0.0, 1.0),
                child: Transform.translate(
                  offset: Offset(0, 10 * k * (1 - t)),
                  child: Transform.scale(scale: 0.96 + 0.04 * t, child: child),
                ),
              );
            },
            child: card,
          ),
        ),
      ),
    );
  }
}

/// 卡片浮上來的速度曲線（會稍微衝過頭再回來）。
const _handoffIn = Cubic(0.2, 0.9, 0.3, 1.2);

/// 雙向箭頭的位移：0% 與 100% 在原處，30% 往左 3，65% 往右 3，中間照 --ease 補。
double _swapOffset(double t) {
  if (t < 0.3) return -3 * tapEase.transform(t / 0.3);
  if (t < 0.65) return -3 + 6 * tapEase.transform((t - 0.3) / 0.35);
  return 3 - 3 * tapEase.transform((t - 0.65) / 0.35);
}
