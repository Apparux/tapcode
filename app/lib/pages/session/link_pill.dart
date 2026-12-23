// 會話串流中斷時的提示：對應 web/src/SessionView.tsx 的 `.link-pill`（styles.css 的「.link-pill」）。浮在對話與終端
// （`.stage`）上方正中間：上緣 22、左右至少各留 20，一個圖示、一行字、一顆按鈕。
// - 在另一台裝置的「设备」裡被斷開：「这个页面已在另一台设备上断开」與「重新连接」（不會自己重連，按下才重新接上）。
// - 斷線超過 4 秒（會話畫面計時，短暫重連時不閃）：「连接已断开，正在重试」與「立即重连」。
// 樣子：--bg 底、1px --border 框、膠囊圓角、浮起的陰影（--shadow-float），出現時 menu-in 200 毫秒；字 12.5（介面縮放）、
// --fg-2，放不下時省略；圖示 14、--muted-fg；按鈕 26 高、左右 10、品牌色 500 字重，滑鼠滑過 --brand-soft 底（觸控沒有
// 滑過）。內距 4 4 4 12、間隔 8。固定的 CSS 像素在滑鼠操作時乘 desktopPx。主題的掛勾是 notice（跟 `.git-notice` 同一組）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, TouchHitPad;
import '../../ui/icon.dart';
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';

/// 浮在 `.stage` 上的連線提示；[kicked] 是在別台被斷開的那一種，不然是斷線在重試。按鈕都是 [onReconnect]
/// （SessionStream.reconnect：立即重新接上）。[reconnecting] 為 true 時顯示重連中轉圈態。
class LinkPill extends StatefulWidget {
  const LinkPill({super.key, required this.kicked, required this.onReconnect, this.reconnecting = false});

  final bool kicked;
  final VoidCallback onReconnect;
  final bool reconnecting;

  @override
  State<LinkPill> createState() => _LinkPillState();
}

class _LinkPillState extends State<LinkPill> with SingleTickerProviderStateMixin {
  late final _in = AnimationController(vsync: this, duration: TapMotion.normal)..forward();
  var _hover = false;
  var _down = false;
  var _busy = false;
  Timer? _busyReset;

  @override
  void didUpdateWidget(LinkPill old) {
    super.didUpdateWidget(old);
    if (old.kicked != widget.kicked || old.reconnecting != widget.reconnecting) {
      _busyReset?.cancel();
      _busy = false;
    }
  }

  @override
  void dispose() {
    _busyReset?.cancel();
    _in.dispose();
    super.dispose();
  }

  void _reconnect() {
    if (widget.reconnecting || _busy) return;
    setState(() => _busy = true);
    _busyReset?.cancel();
    _busyReset = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _busy = false);
    });
    widget.onReconnect();
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final touch = UiScale.touchOf(context);
    final k = touch ? 1.0 : desktopPx;
    final busy = widget.reconnecting || _busy;
    final text = widget.kicked ? '这个页面已在另一台设备上断开' : '连接已断开，正在重试';
    final action = busy
        ? '正在重连…'
        : widget.kicked
        ? '重新连接'
        : '立即重连';
    // 減少動態效果時直接出現。
    final curve = MediaQuery.disableAnimationsOf(context)
        ? const AlwaysStoppedAnimation(1.0)
        : CurvedAnimation(parent: _in, curve: tapEase);
    // 12.5 × 介面縮放（觸控 13/14），行高 1.5（網頁端量到 11.6071/17.4107）。
    final style = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    // 淡入期間保留語意（liveRegion：出現的那一格就念得出來）。
    // 左右留出餘裕，避開對話右上角搜尋圓鈕（ChatSearchButton）與頂部收起條（_CollapseBar）。
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: touch ? 28 : 24 * desktopPx),
      child: FadeTransition(
        opacity: curve,
        alwaysIncludeSemantics: true,
        child: AnimatedBuilder(
          animation: curve,
          // menu-in：從上方 4 落下、從 97% 放大。
          builder: (context, child) => Transform.translate(
            offset: Offset(0, -4 * k * (1 - curve.value)),
            child: Transform.scale(scale: 0.97 + 0.03 * curve.value, child: child),
          ),
          child: Semantics(
            container: true,
            liveRegion: true,
            child: ThemePart(
              part: 'notice',
              effects: false,
              builder: (context, part) {
                final border = Border.all(color: c.border, width: k);
                final radius = BorderRadius.circular(TapSizes.radiusPill);
                return Container(
                  padding: EdgeInsets.fromLTRB(12 * k, 4 * k, 4 * k, 4 * k),
                  decoration: part.isEmpty
                      ? BoxDecoration(
                          color: c.panelBg,
                          border: border,
                          borderRadius: radius,
                          boxShadow: theme.shadows.shadowFloat,
                        ).withInset(theme.shadows.floatInset)
                      : PartSurface(
                          part,
                          color: c.panelBg,
                          border: border,
                          radius: radius,
                          shadows: theme.shadows.shadowFloat,
                          inset: theme.shadows.floatInset,
                          current: c.fg2,
                          scale: k,
                        ).decoration(context),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TapIconView(widget.kicked ? TapIcon.unplug : TapIcon.wifiOff, size: 14 * k, color: c.mutedFg),
                      SizedBox(width: 8 * k),
                      Flexible(
                        child: Text(
                          PartText.text(part, text),
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: PartText.style(part, style),
                        ),
                      ),
                      SizedBox(width: 8 * k),
                      // 按鈕自己一個節點（container），不然名稱併進提示那一句（「…正在重试\n立即重连」），照名稱點不到。
                      TouchHitPad(
                        minWidth: touch ? 76 : 0,
                        minHeight: touch ? 36 : 0,
                        child: FocusTap(
                          onTap: busy ? null : _reconnect,
                          radius: radius.topLeft.x,
                          child: Semantics(
                            container: true,
                            button: true,
                            enabled: !busy,
                            label: action,
                            excludeSemantics: true,
                            onTap: busy ? null : _reconnect,
                            child: MouseRegion(
                              cursor: busy ? MouseCursor.defer : SystemMouseCursors.click,
                              onEnter: (_) => setState(() => _hover = true),
                              onExit: (_) => setState(() => _hover = false),
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTapDown: busy ? null : (_) => setState(() => _down = true),
                                onTapCancel: () => setState(() => _down = false),
                                onTapUp: (_) => setState(() => _down = false),
                                onTap: busy ? null : _reconnect,
                                child: Container(
                                  height: 26 * k,
                                  padding: EdgeInsets.symmetric(horizontal: 10 * k),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: !busy && (_down || (_hover && !touch)) ? c.brandSoft : null,
                                    borderRadius: radius,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    spacing: 5 * k,
                                    children: [
                                      if (busy) Spinner(size: 13 * k, color: c.brand),
                                      Text(
                                        action,
                                        style: style.copyWith(color: c.brand, fontWeight: tapWeight(FontWeight.w500)),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
