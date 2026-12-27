// 左側欄成員列的內容（聊天清單樣式）：頭像與狀態點、名稱、上下文用量、時間，第二行寫最新一句與未讀。
// 外殼（按下、右鍵、長按、鍵盤聚焦）在 sidebar.dart；第二行寫什麼、用不用兩行在 logic/team_member_row.dart。
import 'dart:async';
import 'dart:ui' show lerpDouble;

import 'package:flutter/widgets.dart';

import '../../logic/team_member_row.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/member_avatar.dart';
import '../../ui/state_mark.dart';
import '../../ui/status_gauges.dart';
import '../../ui/title_tip.dart';

/// 列高暫時不變的時機：清單正在捲動、右鍵選單開著、手指或滑鼠按著（含拖曳），以及滑鼠剛在清單上移動過（正要點某一列）。
/// 放開之後通知各列補上高度。
class RowHeightHold extends ChangeNotifier {
  /// 滑鼠停住這麼久之後才算不是正要點擊。
  static const settle = Duration(milliseconds: 700);

  var _scrolling = false;
  var _menu = false;
  var _pressed = 0;
  var _moved = false;
  var _disposed = false;
  Timer? _timer;
  Timer? _again;

  /// [chosen] 是剛被打開的那一列：點擊已經完成，不必再等滑鼠停住（往下長高，游標仍在同一列）。
  bool holds({bool chosen = false}) => _scrolling || _menu || _pressed > 0 || (_moved && !chosen);

  void _change(VoidCallback update) {
    final before = holds();
    update();
    // 按著的當下側欄可能已經收掉（點了一列之後抽屜關上），放開時不再通知。
    if (!_disposed && before && !holds()) notifyListeners();
  }

  void scrolling(bool value) => _change(() => _scrolling = value);

  /// 在 build 裡呼叫：放開時等這一格畫完再通知。
  void menu(bool value) {
    if (_menu == value) return;
    _menu = value;
    if (!value) _again ??= Timer(Duration.zero, _release);
  }

  void _release() {
    _again = null;
    if (!holds()) notifyListeners();
  }

  void pressed(bool down) => _change(() => _pressed = down ? _pressed + 1 : (_pressed > 0 ? _pressed - 1 : 0));

  void moved() {
    _moved = true;
    _timer?.cancel();
    _timer = Timer(settle, left);
  }

  /// 滑鼠停住或離開清單。
  void left() {
    _timer?.cancel();
    _timer = null;
    _change(() => _moved = false);
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _again?.cancel();
    super.dispose();
  }
}

/// 一列要顯示的內容；[line] 是 null 時只有一行。
class TeamMemberChatRow extends StatefulWidget {
  const TeamMemberChatRow({
    super.key,
    required this.agent,
    required this.color,
    required this.title,
    required this.dotColor,
    required this.surface,
    required this.px,
    this.hollowDot = false,
    this.dimmed = false,
    this.active = false,
    this.unread = false,
    this.line,
    this.twoLines = false,
    this.time,
    this.contextPercent,
    this.trailingLabel,
    this.trailingMono = false,
    this.mark,
    this.hold,
  });

  /// 成員的 CLI。
  final String agent;

  /// 成員的固定顏色（統籌是品牌色）。
  final Color color;
  final String title;
  final Color dotColor;

  /// 狀態點外圈與頭像混色用的底色（這一列底下的顏色）。
  final Color surface;
  final double px;
  final bool hollowDot;
  final bool dimmed;
  final bool active;
  final bool unread;
  final MemberLine? line;
  final bool twoLines;

  /// 第一行右邊的相對時間；只有一行時先寫 [trailingLabel]。
  final String? time;

  /// 上下文已用百分比；沒有資料時是 null，不畫圓環。
  final int? contextPercent;

  /// 只有一行時右邊寫的字（任務編號、「待启动」「休眠」）。
  final String? trailingLabel;
  final bool trailingMono;

  /// 用外框時（ui/notch_frame.dart）：狀態寫在頭像左邊固定的一欄，頭像不疊狀態點、大小不隨行數變。null 時照舊疊在頭像上。
  final MarkKind? mark;
  final RowHeightHold? hold;

  @override
  State<TeamMemberChatRow> createState() => _TeamMemberChatRowState();
}

class _TeamMemberChatRowState extends State<TeamMemberChatRow> with SingleTickerProviderStateMixin {
  bool get _wanted => widget.twoLines && widget.line != null;

  late bool _open = _wanted;
  late final _controller = AnimationController(vsync: this, value: _open ? 1 : 0);

  /// 收起時第二行照原本的內容淡出，不先換成別的或變成空白。
  late MemberLine? _line = widget.line;

  @override
  void initState() {
    super.initState();
    widget.hold?.addListener(_sync);
  }

  @override
  void didUpdateWidget(TeamMemberChatRow old) {
    super.didUpdateWidget(old);
    if (old.hold != widget.hold) {
      old.hold?.removeListener(_sync);
      widget.hold?.addListener(_sync);
    }
    if (widget.line != null) _line = widget.line;
    _sync();
  }

  @override
  void dispose() {
    widget.hold?.removeListener(_sync);
    _controller.dispose();
    super.dispose();
  }

  void _sync() {
    if (!mounted || _wanted == _open) return;
    if (widget.hold?.holds(chosen: widget.active) ?? false) return;
    _open = _wanted;
    final target = _open ? 1.0 : 0.0;
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.value = target;
    } else {
      unawaited(_controller.animateTo(target, duration: TapMotion.fast, curve: TapMotion.ease));
    }
  }

  Widget _avatar(TapColors c, double t) {
    final px = widget.px;
    final size = lerpDouble(20, 26, t)! * px;
    final dot = lerpDouble(6, 7, t)! * px;
    return SizedBox(
      width: 26 * px,
      child: Center(
        child: SizedBox.square(
          dimension: size,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Opacity(
                opacity: widget.dimmed ? 0.55 : 1.0,
                child: MemberAvatar(agent: widget.agent, size: size, color: widget.color, surface: widget.surface),
              ),
              Positioned(
                right: -2 * px,
                bottom: -2 * px,
                child: Container(
                  key: const ValueKey('member-state-dot'),
                  width: dot,
                  height: dot,
                  decoration: BoxDecoration(
                    color: widget.hollowDot ? widget.surface : widget.dotColor,
                    border: widget.hollowDot ? Border.all(color: c.mutedFg, width: 1.2 * px) : null,
                    shape: BoxShape.circle,
                    boxShadow: [BoxShadow(color: widget.surface, spreadRadius: 1.5 * px)],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 記號那一欄與固定大小的頭像，對齊第一行。
  Widget _marked(TapColors c, MarkKind mark) {
    final px = widget.px;
    const line = 17.0;
    Widget slot(double size, Widget child) => SizedBox(
      width: size,
      height: line,
      child: OverflowBox(minHeight: 0, maxHeight: size, child: child),
    );
    return Row(
      spacing: 6 * px,
      children: [
        slot(10 * px, StateMark(mark, size: 10 * px)),
        slot(
          20 * px,
          Opacity(
            opacity: widget.dimmed ? 0.55 : 1.0,
            child: MemberAvatar(agent: widget.agent, size: 20 * px, color: widget.color, surface: widget.surface),
          ),
        ),
      ],
    );
  }

  Widget _firstLine(TapColors c, double t) {
    final px = widget.px;
    final strong = widget.active || widget.unread;
    // 有記號那一欄時每一列都安靜一點：上下文用到一半以上才畫圓環（讀屏的說明照樣寫）。
    final percent = widget.mark != null && (widget.contextPercent ?? 0) < 50 ? null : widget.contextPercent;
    final small = TapText.sans(
      10.2143,
      height: 14.0,
      color: c.mutedFg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final label = _open ? null : widget.trailingLabel;
    final trailing = label ?? widget.time;
    return Row(
      spacing: 6 * px,
      children: [
        Expanded(
          child: Text(
            widget.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(
              12.0714,
              height: 17.0,
              weight: strong ? FontWeight.w600 : (_open ? FontWeight.w500 : FontWeight.w400),
              color: widget.active || _open
                  ? c.fg
                  : widget.dimmed
                  ? c.mutedFg
                  : c.fg2,
            ),
          ),
        ),
        if (percent != null)
          TitleTip(
            message: '上下文已用 $percent%',
            child: ContextPie(key: const ValueKey('member-context'), percent: percent, color: c.fg2, size: 12),
          ),
        if (trailing != null && trailing.isNotEmpty)
          Text(
            trailing,
            maxLines: 1,
            style: label != null && widget.trailingMono ? TapText.mono(10.0, height: 14.0, color: c.mutedFg) : small,
          ),
      ],
    );
  }

  Widget _secondLine(TapColors c, MemberLine line) {
    final px = widget.px;
    final waiting = line.kind == MemberLineKind.waiting;
    return Padding(
      padding: EdgeInsets.only(top: 1 * px),
      child: Row(
        spacing: 5 * px,
        children: [
          if (waiting && widget.mark == null)
            Container(
              padding: EdgeInsets.symmetric(horizontal: 4 * px, vertical: 0.5 * px),
              decoration: BoxDecoration(
                color: c.warning.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(TapSizes.radiusXs * px),
              ),
              child: Text(
                '待你处理',
                maxLines: 1,
                style: TapText.sans(10.0, height: 13.5, weight: FontWeight.w600, color: mix(c.warning, 0.75, c.fg)),
              ),
            ),
          Expanded(
            child: Text(
              line.text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(
                10.6786,
                height: 15.0,
                color: waiting && widget.mark != null
                    ? mix(c.warning, 0.75, c.fg)
                    : waiting || widget.unread
                    ? c.fg2
                    : c.mutedFg,
              ),
            ),
          ),
          if (widget.unread && widget.mark == null)
            Container(
              key: const ValueKey('member-unread'),
              width: 7 * px,
              height: 7 * px,
              decoration: BoxDecoration(color: c.brandFill, shape: BoxShape.circle),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final line = _line;
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final t = _controller.value;
        final mark = widget.mark;
        return Padding(
          padding: EdgeInsets.symmetric(vertical: (mark != null ? 2 : lerpDouble(0, 2, t)!) * widget.px),
          child: Row(
            crossAxisAlignment: mark != null ? CrossAxisAlignment.start : CrossAxisAlignment.center,
            spacing: 8 * widget.px,
            children: [
              mark != null ? _marked(c, mark) : _avatar(c, t),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _firstLine(c, t),
                    if (t > 0 && line != null)
                      ClipRect(
                        child: Align(
                          alignment: Alignment.topLeft,
                          heightFactor: t,
                          child: Opacity(opacity: t, child: _secondLine(c, line)),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
