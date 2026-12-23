// 對話下面的終端面板（電腦上，設定 → 外观 → 终端的「开的终端」選了「对话下面」）。對應 web/src/ShellDock.tsx 與 shells.css 的
// `.shell-dock`：跟右側欄的「终端」是同一份（會話底下開的終端），只是換到對話下面、整個會話區那麼寬；上緣一條接縫，右上角
// 收起（頂欄的「下面的终端」再打開）。拖上緣調整高度的把手畫在會話畫面裡（[ShellDockHandle]，一半伸到接縫上面）；高度的
// 算法在 lib/logic/shell_dock.dart。
import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../logic/shell_dock.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/icon.dart';
import '../../ui/resize_handle.dart';
import '../../ui/ui_scale.dart';
import 'inspector_parts.dart' show InspIconButton;
import 'shells_panel.dart';

class ShellDock extends StatelessWidget {
  const ShellDock({
    super.key,
    required this.space,
    required this.session,
    required this.height,
    required this.onClose,
    this.fontSize = 13,
    this.onFontSize,
  });

  final ServerSpace space;

  /// 主會話：終端開在它的專案目錄。
  final Session session;

  /// 面板的高（CSS 像素，含上緣的線）。
  final double height;
  final VoidCallback onClose;

  /// 終端的字號照主終端的設定。
  final int fontSize;
  final ValueChanged<int>? onFontSize;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        height: height * px,
        decoration: BoxDecoration(
          color: c.surface,
          border: Border(
            top: BorderSide(color: c.border, width: px),
          ),
        ),
        child: Stack(
          children: [
            Positioned.fill(
              child: ShellsPanel(
                space: space,
                session: session,
                sheet: false,
                dock: true,
                fontSize: fontSize,
                onFontSize: onFontSize,
              ),
            ),
            // 收起（`.shell-dock-close`）：右上角，離上 8、右 10。
            Positioned(
              top: 8 * px,
              right: 10 * px,
              child: InspIconButton(icon: TapIcon.chevronDown, label: '收起下面的终端', small: true, size: 16, onTap: onClose),
            ),
          ],
        ),
      ),
    );
  }
}

/// 拖上緣調整高度（`.shell-dock-handle`）：8 高、一半伸到接縫上面，滑過時接縫亮一條品牌色；雙擊回到預設，↑↓ 每次 16。
/// [space] 是整個會話區的高（CSS 像素），面板不能把對話與輸入卡擠沒了。
class ShellDockHandle extends StatefulWidget {
  const ShellDockHandle({
    super.key,
    required this.height,
    required this.space,
    required this.onDrag,
    required this.onStart,
    required this.onEnd,
    required this.onHeight,
  });

  /// 現在畫出來的高（CSS 像素）。
  final double height;
  final double space;

  /// 拖動中的高（CSS 像素，已照範圍夾好）。
  final ValueChanged<double> onDrag;
  final VoidCallback onStart;
  final VoidCallback onEnd;

  /// 雙擊、方向鍵：直接存成這個高。
  final ValueChanged<double> onHeight;

  @override
  State<ShellDockHandle> createState() => _ShellDockHandleState();
}

class _ShellDockHandleState extends State<ShellDockHandle> {
  /// 按下時的高與之後移了多少（照按下的那一點算，拖過頭再拖回來時照實際的位置）。
  var _start = 0.0;
  var _moved = 0.0;

  @override
  Widget build(BuildContext context) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final top = shellDockTop(widget.space);
    double clamp(double value) => value.clamp(shellDockMin, top).roundToDouble();
    return ResizeHandle(
      label: '拖动调整终端的高度',
      bar: ResizeBar.top,
      px: px,
      value: widget.height,
      onStart: () {
        _start = widget.height;
        _moved = 0;
        widget.onStart();
      },
      // 往上拖變高。
      onDrag: (dy) {
        _moved -= dy / px;
        widget.onDrag(clamp(_start + _moved));
      },
      onEnd: widget.onEnd,
      onReset: () => widget.onHeight(shellDockInitial),
      onStep: (step) => widget.onHeight(clamp(widget.height + step * 16)),
    );
  }
}
