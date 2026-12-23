// 操作結果的提示（「已用新的配置重新连接，对话接着来」；網頁端 git 操作的結果也用它）：畫面上方正中間一行字的膠囊，
// 幾秒後自己淡掉，最多疊三條。對應 web/src/gitNotice.ts 的 notify 與 gitNotice.css 的 .git-notices、.git-notice：
// 上緣 max(58, 安全區 + 50)，左右置中，最寬 min(420, 畫面寬 − 32)；出現時 menu-in 200 毫秒，3.2 秒後（錯誤 6 秒）
// 200 毫秒淡掉；點得穿（pointer-events: none）。畫在最上層的 Overlay，蓋過開著的頁面與選單。上緣、寬、內距都是網頁端的
// 固定 CSS 像素：滑鼠操作時乘 desktopPx（整個畫面放大 14/13 之後剛好）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'controls.dart' show mix;
import 'theme_part.dart';
import 'ui_scale.dart';

/// 浮出一條提示；[error] 是失敗的（紅字、紅框，留 6 秒）。
void showGitNotice(BuildContext context, String text, {bool error = false}) {
  if (text.isEmpty) return;
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;
  final host = _host;
  if (host == null || !host.mounted || !identical(_overlay, overlay)) {
    // 第一條，或換了一個畫面（上一層已經不在了）：重新放一層。
    if (host != null && host.mounted) host.remove();
    _items.value = const [];
    _overlay = overlay;
    overlay.insert(_host = OverlayEntry(builder: (_) => const _Notices()));
  }
  final list = [..._items.value, (id: _next++, text: text, error: error)];
  // 最多留三條。
  _items.value = list.sublist(math.max(0, list.length - 3));
}

typedef _Notice = ({int id, String text, bool error});

final _items = ValueNotifier<List<_Notice>>(const []);
OverlayEntry? _host;
OverlayState? _overlay;
var _next = 0;

void _remove(int id) {
  _items.value = [
    for (final item in _items.value)
      if (item.id != id) item,
  ];
  final host = _host;
  if (_items.value.isEmpty && host != null && host.mounted) {
    host.remove();
    _host = null;
  }
}

class _Notices extends StatelessWidget {
  const _Notices();

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Positioned(
      top: math.max(58 * k, media.padding.top + 50 * k),
      left: 0,
      right: 0,
      child: IgnorePointer(
        child: Semantics(
          liveRegion: true,
          child: ValueListenableBuilder(
            valueListenable: _items,
            builder: (context, items, _) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (index, item) in items.indexed)
                  Padding(
                    key: ValueKey(item.id),
                    padding: EdgeInsets.only(top: index == 0 ? 0 : 6 * k),
                    child: _Pill(notice: item, maxWidth: math.min(420 * k, media.size.width - 32 * k)),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Pill extends StatefulWidget {
  const _Pill({required this.notice, required this.maxWidth});

  final _Notice notice;
  final double maxWidth;

  @override
  State<_Pill> createState() => _PillState();
}

class _PillState extends State<_Pill> with SingleTickerProviderStateMixin {
  late final _in = AnimationController(vsync: this, duration: TapMotion.normal)..forward();
  var _leaving = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(Duration(milliseconds: widget.notice.error ? 6000 : 3200), () {
      if (!mounted) return;
      setState(() => _leaving = true);
      _timer = Timer(const Duration(milliseconds: 200), () => _remove(widget.notice.id));
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _in.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final error = widget.notice.error;
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    // 減少動態效果時直接出現（gitNotice.css 的 prefers-reduced-motion）。
    final curve = MediaQuery.disableAnimationsOf(context)
        ? const AlwaysStoppedAnimation(1.0)
        : CurvedAnimation(parent: _in, curve: tapEase);
    return AnimatedOpacity(
      opacity: _leaving ? 0 : 1,
      duration: TapMotion.normal,
      curve: Curves.ease,
      child: FadeTransition(
        opacity: curve,
        child: AnimatedBuilder(
          animation: curve,
          builder: (context, child) => Transform.translate(
            offset: Offset(0, -4 * k * (1 - curve.value)),
            child: Transform.scale(scale: 0.97 + 0.03 * curve.value, child: child),
          ),
          // 主題的掛勾樣式（`[data-part="notice"]`，`.git-notice`）：底、框、圓角、陰影與字。
          child: ThemePart(
            part: 'notice',
            effects: false,
            builder: (context, part) {
              final border = Border.all(
                color: error ? mix(c.destructive, 0.4, const Color(0x00000000)) : c.border,
                width: k,
              );
              final radius = BorderRadius.circular(error ? TapSizes.radiusLg * k : TapSizes.radiusPill);
              final ink = error ? c.destructive : c.fg;
              return Container(
                constraints: BoxConstraints(maxWidth: widget.maxWidth),
                padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 8 * k),
                decoration: part.isEmpty
                    ? BoxDecoration(
                        color: c.bg,
                        border: border,
                        borderRadius: radius,
                        boxShadow: theme.shadows.shadowOverlay,
                      ).withInset(theme.shadows.overlayInset)
                    : PartSurface(
                        part,
                        color: c.bg,
                        border: border,
                        radius: radius,
                        shadows: theme.shadows.shadowOverlay,
                        inset: theme.shadows.overlayInset,
                        current: ink,
                        scale: k,
                      ).decoration(context),
                child: Text(
                  PartText.text(part, widget.notice.text),
                  textAlign: TextAlign.center,
                  style: PartText.style(part, TapText.sans(12.0714, height: 17.5036, color: ink)),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
