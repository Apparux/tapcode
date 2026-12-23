// 防誤觸文字選取的點擊元件：供位於 SelectionArea 內的展開／收起與操作按鈕使用。
//
// Flutter 的 SelectableRegion 為滑鼠註冊了 TapAndPanGestureRecognizer，拖曳門檻只有 2 邏輯像素
// （kPrecisePointerPanSlop），且連點兩下會在 PointerDown 當下立刻觸發單詞選取。按鈕若只用
// GestureDetector(onTap) 且未停用選取容器，滑鼠點擊微移或快速展開後關閉都會被外層搶走手勢並反白文字。
// 這裡同時：
// 1. 以 SelectionContainer.disabled 阻止按鈕內部文字註冊為可選取節點；
// 2. 對滑鼠主鍵使用立即勝出競技場的點擊辨識器，避免外層選取拖曳／雙擊介入，放開時位於按鈕內才觸發 onTap；
// 3. 對觸控與觸控板等其他指標沿用標準 TapGestureRecognizer，不干擾清單捲動與原生手勢。
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// 滑鼠以外的指標（觸控、觸控筆、觸控板等）走標準 TapGestureRecognizer，保留清單捲動競爭。
final Set<PointerDeviceKind> _nonMouseDevices = PointerDeviceKind.values
    .where((kind) => kind != PointerDeviceKind.mouse)
    .toSet();

class NoSelectTap extends StatefulWidget {
  const NoSelectTap({
    super.key,
    required this.onTap,
    required this.child,
    this.onTapDown,
    this.onTapUp,
    this.onTapCancel,
    this.behavior = HitTestBehavior.opaque,
    this.cursor,
  });

  final VoidCallback? onTap;
  final Widget child;
  final GestureTapDownCallback? onTapDown;
  final GestureTapUpCallback? onTapUp;
  final GestureTapCancelCallback? onTapCancel;
  final HitTestBehavior behavior;

  /// 滑鼠移上去時的游標；未指定時可點擊按鈕為小手（click），不可點擊時交給外層（defer）。
  final MouseCursor? cursor;

  @override
  State<NoSelectTap> createState() => _NoSelectTapState();
}

class _NoSelectTapState extends State<NoSelectTap> {
  bool get _interactive =>
      widget.onTap != null || widget.onTapDown != null || widget.onTapUp != null || widget.onTapCancel != null;

  bool _containsGlobal(Offset globalPosition) {
    if (!mounted) return false;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    // 放寬 4 邏輯像素容錯，滑鼠點擊邊緣微移時仍穩定完成點擊。
    return (Offset.zero & box.size).inflate(4).contains(box.globalToLocal(globalPosition));
  }

  @override
  Widget build(BuildContext context) {
    if (!_interactive) {
      return SelectionContainer.disabled(child: widget.child);
    }
    final cursor = widget.cursor ?? (widget.onTap != null ? SystemMouseCursors.click : MouseCursor.defer);
    return SelectionContainer.disabled(
      child: MouseRegion(
        cursor: cursor,
        child: RawGestureDetector(
          behavior: widget.behavior,
          gestures: <Type, GestureRecognizerFactory>{
            TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              () => TapGestureRecognizer(debugOwner: this, supportedDevices: _nonMouseDevices),
              (instance) {
                instance
                  ..onTapDown = widget.onTapDown
                  ..onTapUp = widget.onTapUp
                  ..onTapCancel = widget.onTapCancel
                  ..onTap = widget.onTap;
              },
            ),
            _MouseButtonTapRecognizer: GestureRecognizerFactoryWithHandlers<_MouseButtonTapRecognizer>(
              () => _MouseButtonTapRecognizer(debugOwner: this),
              (instance) {
                instance
                  ..onTapDown = widget.onTapDown
                  ..onTapUp = widget.onTapUp
                  ..onTapCancel = widget.onTapCancel
                  ..onTap = widget.onTap
                  ..containsGlobal = _containsGlobal;
              },
            ),
          },
          child: widget.child,
        ),
      ),
    );
  }
}

/// 滑鼠左鍵按鈕點擊辨識器：按下當下立即贏得手勢競技場，阻斷外層 SelectableRegion 的微移拖選與雙擊選詞；
/// 放開時依游標是否仍在按鈕範圍內決定觸發點擊或取消。
class _MouseButtonTapRecognizer extends OneSequenceGestureRecognizer {
  _MouseButtonTapRecognizer({super.debugOwner}) : super(supportedDevices: const {PointerDeviceKind.mouse});

  GestureTapDownCallback? onTapDown;
  GestureTapUpCallback? onTapUp;
  GestureTapCancelCallback? onTapCancel;
  VoidCallback? onTap;
  bool Function(Offset globalPosition)? containsGlobal;

  int? _pointer;

  @override
  bool isPointerAllowed(PointerDownEvent event) {
    if (event.buttons != kPrimaryMouseButton) return false;
    if (onTap == null && onTapDown == null && onTapUp == null && onTapCancel == null) return false;
    return super.isPointerAllowed(event);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    _pointer = event.pointer;
    // 在按下當下勝出競技場，避免外層 SelectableRegion 啟動文字選取。
    resolve(GestureDisposition.accepted);
    onTapDown?.call(
      TapDownDetails(globalPosition: event.position, localPosition: event.localPosition, kind: event.kind),
    );
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerUpEvent) {
      _pointer = null;
      stopTrackingPointer(event.pointer);
      final inside = containsGlobal?.call(event.position) ?? true;
      if (inside) {
        onTapUp?.call(
          TapUpDetails(globalPosition: event.position, localPosition: event.localPosition, kind: event.kind),
        );
        onTap?.call();
      } else {
        onTapCancel?.call();
      }
    } else if (event is PointerCancelEvent) {
      _pointer = null;
      stopTrackingPointer(event.pointer);
      onTapCancel?.call();
    }
  }

  @override
  void rejectGesture(int pointer) {
    if (pointer == _pointer) {
      _pointer = null;
      onTapCancel?.call();
    }
    super.rejectGesture(pointer);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  String get debugDescription => 'mouse button tap';
}
