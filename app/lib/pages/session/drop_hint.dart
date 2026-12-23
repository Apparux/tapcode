// 把檔案拖進會話畫面（對應網頁端 SessionView.tsx 的 dropping 與 styles.css 的 `.drop-hint`）：拖著檔案經過會話
// 畫面時蓋上一層提示，上方一塊「移到这里取消」（手指或游標在那裡時寫「松开即取消」、變紅，鬆手不加入），其餘是「松开即可加到
// 输入框」；在那裡鬆手就上傳，引用接在輸入卡的草稿後面（跟「+」選檔、貼上同一條路，見 session_screen.dart 的 _dropFiles）。
// - 系統的拖放（Finder、iPhone 別的 App、瀏覽器）經 platform/drop_files.dart 交過來：會話畫面眼前、能輸入、上面沒有蓋著別的
//   頁面時才收（[SessionDrop.enabled] 加上 ModalRoute.isCurrent）。
// - 對話裡的圖可以拖進會話（網頁端是瀏覽器把 `<img>` 當成檔案拖，iPhone 上長按圖片拖起來）：App 用 Flutter 自己的拖動，
//   觸控長按、滑鼠按著拖（[DraggedImage]、[dropDraggable]，對話裡的縮圖在 chat_images.dart 接上），鬆手時讀原圖上傳。
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/drop_zone.dart';
import '../../platform/drop_files.dart';
import '../../platform/paste_files.dart' show PastedFile;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/dashed_border.dart';
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';

/// 要上傳的一個項目（跟 session_screen.dart 的上傳佇列收的一樣）：名稱、類型、讀內容的方法，以及是否為資料夾。
typedef DropUpload = ({String name, String? type, Future<Uint8List> Function() read, bool isDirectory});

/// 將剪貼簿或系統拖放交來的 [PastedFile] 轉成 [DropUpload]（帶讀取錯誤時回報該錯誤，超過上限未附內容時回報「文件太大」）。
DropUpload dropUploadOfPasted(PastedFile file) => (
  name: file.name,
  type: file.type,
  isDirectory: file.isDirectory,
  read: () async {
    if (file.error != null && file.error!.isNotEmpty) {
      throw ApiError(file.error!, 400);
    }
    return file.bytes ?? (throw const ApiError('文件太大', 413));
  },
);

/// 從對話裡拖出來的圖：讀原圖的方法與它的路徑（工具寫入的圖片檔、回覆裡的圖，取檔名用；你的訊息附的圖沒有）。
class DraggedImage {
  const DraggedImage({required this.read, this.path});

  final Future<Uint8List> Function() read;
  final String? path;
}

/// 會話畫面收拖進來的檔案：[child] 上面在拖動時蓋著提示（`.drop-hint`）。
class SessionDrop extends StatefulWidget {
  const SessionDrop({super.key, required this.enabled, required this.onFiles, required this.child, this.top = 0});

  /// 收不收（眼前、能輸入：網頁端的 `canInput`，看不到的會話畫面不收）。
  final bool enabled;

  /// 上面不算會話畫面的高：電腦上併進標籤列的那一行（網頁端的 `.session` 在標籤列下面，`top: var(--tabbar-h)`；App 的
  /// 標籤列畫在會話畫面的頂欄裡）。提示與收得下的範圍都從它下面開始。
  final double top;

  /// 在加入的那一塊鬆手：要上傳的檔案。
  final ValueChanged<List<DropUpload>> onFiles;

  final Widget child;

  /// 這一塊收不收拖進來的東西（對話裡的圖照它決定能不能拖起來）。
  static bool enabledOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_DropScope>()?.enabled ?? false;

  @override
  State<SessionDrop> createState() => _SessionDropState();
}

class _SessionDropState extends State<SessionDrop> implements DropReceiver {
  /// 系統的拖放經過哪一塊。
  DropPhase? _native;

  /// App 自己的拖動（對話裡的圖）經過哪一塊。
  DropPhase? _inApp;

  /// 上面沒有蓋著別的頁面（推入的一頁、對話框、選單）。
  var _current = true;

  bool get _active => widget.enabled && _current;

  @override
  void initState() {
    super.initState();
    DropFiles.listen();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _current = ModalRoute.of(context)?.isCurrent ?? true;
    _sync();
  }

  @override
  void didUpdateWidget(SessionDrop old) {
    super.didUpdateWidget(old);
    if (old.enabled != widget.enabled) _sync();
  }

  @override
  void dispose() {
    DropFiles.release(this);
    super.dispose();
  }

  void _sync() {
    if (_active) {
      DropFiles.claim(this);
      return;
    }
    DropFiles.release(this);
    _native = null;
    _inApp = null;
  }

  /// 取消區頂端離會話畫面的頂端多遠：網頁端是 inset 8（整頁伸到 iPhone 的狀態列底下，取消區被動態島蓋住一半）；App 躲開
  /// 狀態列，至少 8。電腦上有標籤列時從它下面算。
  double _top(double px) => widget.top + math.max(8 * px, MediaQuery.paddingOf(context).top);

  @override
  DropZones? get dropZones {
    if (!mounted) return null;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    for (RenderObject? node = box.parent; node != null; node = node.parent) {
      if (node is RenderBox && (!node.attached || !node.hasSize)) return null;
    }
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final size = box.size;
    final area = Rect.fromLTRB(0, math.min(widget.top, size.height), size.width, size.height);
    final local = DropZones.of(area, inset: 8 * px, top: _top(px) - area.top, height: 76 * px);
    // 換成整個畫面的座標（電腦上整個畫面放大 14/13，會話畫面在側欄右邊）。
    final toScreen = box.getTransformTo(null);
    return DropZones(
      target: MatrixUtils.transformRect(toScreen, local.target),
      cancel: MatrixUtils.transformRect(toScreen, local.cancel),
    );
  }

  @override
  void dropHover(DropPhase? phase) {
    if (mounted && phase != _native) setState(() => _native = phase);
  }

  @override
  void dropFiles(List<PastedFile> files) {
    if (!mounted || !_active) return;
    widget.onFiles([for (final file in files) dropUploadOfPasted(file)]);
  }

  /// 對話裡的圖在 [global] 鬆手：在加入的那一塊時讀原圖上傳（讀不到時照上傳失敗寫「image：原因」）。
  void _dropImage(DraggedImage image, Offset global) {
    final phase = dropZones?.phaseAt(global);
    setState(() => _inApp = null);
    if (phase != DropPhase.add || !_active) return;
    unawaited(() async {
      DropUpload file;
      try {
        final bytes = await image.read();
        final kind = draggedImageFile(bytes, path: image.path);
        file = (name: kind.name, type: kind.type, isDirectory: false, read: () async => bytes);
      } catch (error) {
        final failure = error is ApiError ? error : ApiError('$error', 0);
        file = (
          name: draggedImageFile(Uint8List(0), path: image.path).name,
          type: null,
          isDirectory: false,
          read: () => throw failure,
        );
      }
      if (mounted && _active) widget.onFiles([file]);
    }());
  }

  @override
  Widget build(BuildContext context) {
    // 會話畫面可能換了位置、大小：畫完把新的範圍交給原生那邊（一樣的不送）。
    if (_active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _active) DropFiles.refresh(this);
      });
    }
    final phase = _native ?? _inApp;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return _DropScope(
      enabled: _active,
      child: DragTarget<DraggedImage>(
        hitTestBehavior: HitTestBehavior.translucent,
        onWillAcceptWithDetails: (_) => _active,
        onMove: (details) {
          final next = dropZones?.phaseAt(details.offset);
          if (next != _inApp) setState(() => _inApp = next);
        },
        onLeave: (_) {
          if (_inApp != null) setState(() => _inApp = null);
        },
        onAcceptWithDetails: (details) => _dropImage(details.data, details.offset),
        builder: (context, _, _) => Stack(
          fit: StackFit.passthrough,
          children: [
            widget.child,
            if (phase != null)
              Positioned.fill(
                child: DropHint(
                  phase: phase,
                  padding: EdgeInsets.fromLTRB(
                    8 * px,
                    _top(px),
                    8 * px,
                    8 * px + MediaQuery.viewInsetsOf(context).bottom,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _DropScope extends InheritedWidget {
  const _DropScope({required this.enabled, required super.child});

  final bool enabled;

  @override
  bool updateShouldNotify(_DropScope old) => old.enabled != enabled;
}

/// 拖動時蓋在會話畫面上的提示（`.drop-hint`，不擋點擊、不進語意）：上方取消區（`.drop-cancel`，高 76），隔 8 是加入的那一塊
/// （`.drop-add`，中間一顆「松开即可加到输入框」）。出現時淡入 120ms；換到取消區時顏色、加入那一塊的透明度 120ms 換過去。
class DropHint extends StatelessWidget {
  const DropHint({super.key, required this.phase, required this.padding});

  final DropPhase phase;

  /// 離會話畫面的邊（inset 8，iPhone 的頂端躲開狀態列，底部躲開鍵盤）。
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final shadows = TapTheme.of(context).shadows;
    // 固定的像素（框線、高、間距、圖示）照 desktopPx 換回網頁端的大小；字是 14u（觸控 13，電腦放大後 14）。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final cancel = phase == DropPhase.cancel;
    final still = MediaQuery.disableAnimationsOf(context);
    final label = TapText.sans(13, height: 19.5, weight: FontWeight.w500);
    final radius = TapSizes.radiusXl * px;
    // `transition`（時長用 TapMotion.fast；沒寫曲線是 CSS 的 ease）。
    final change = TapMotion.fast;
    final body = Padding(
      padding: padding,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: cancel ? 1 : 0),
        duration: still ? Duration.zero : change,
        curve: Curves.ease,
        builder: (context, t, _) {
          final cancelColor = Color.lerp(c.mutedFg, c.destructive, t)!;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8 * px,
            children: [
              // 取消區：平常是灰的虛線框、半透明的底；手指在上面時是紅的實線框、淡紅的底，字寫「松开即取消」。
              CustomPaint(
                foregroundPainter: cancel
                    ? _SolidBorder(cancelColor, 2 * px, radius)
                    : DashedBorder(
                        Color.lerp(mix(c.mutedFg, 0.55, const Color(0x00000000)), c.destructive, t)!,
                        2 * px,
                        radius,
                      ),
                child: Container(
                  height: 76 * px,
                  decoration: BoxDecoration(
                    color: Color.lerp(mix(c.bg, 0.88, const Color(0x00000000)), mix(c.destructive, 0.12, c.bg), t),
                    borderRadius: BorderRadius.circular(radius),
                  ),
                  alignment: Alignment.center,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 8 * px,
                    children: [
                      TapIconView(TapIcon.x, size: 18 * px, color: cancelColor),
                      Text(cancel ? '松开即取消' : '移到这里取消', style: label.copyWith(color: cancelColor)),
                    ],
                  ),
                ),
              ),
              // 加入的那一塊：品牌色的虛線框；手指在取消區時淡下去（看得出鬆手不會加入）。
              Expanded(
                child: Opacity(
                  opacity: 1 - 0.6 * t,
                  child: CustomPaint(
                    foregroundPainter: DashedBorder(c.brand, 2 * px, radius),
                    child: Container(
                      decoration: BoxDecoration(
                        color: mix(c.bg, 0.82, const Color(0x00000000)),
                        borderRadius: BorderRadius.circular(radius),
                      ),
                      alignment: Alignment.center,
                      child: Container(
                        padding: EdgeInsets.symmetric(horizontal: 18 * px, vertical: 12 * px),
                        decoration: BoxDecoration(
                          color: c.bg,
                          borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                          boxShadow: shadows.shadowFloat,
                        ).withInset(shadows.floatInset),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 10 * px,
                          children: [
                            TapIconView(TapIcon.imagePlus, size: 22 * px, color: c.brand),
                            Text('松开即可加到输入框', style: label.copyWith(color: c.fg)),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
    return IgnorePointer(
      child: ExcludeSemantics(
        child: still
            ? body
            // `animation: fade-in 120ms var(--ease)`：出現時淡入（換到取消區不重來）。
            : TweenAnimationBuilder<double>(
                tween: Tween(begin: 0, end: 1),
                duration: change,
                curve: tapEase,
                builder: (context, opacity, child) => Opacity(opacity: opacity, child: child),
                child: body,
              ),
      ),
    );
  }
}

/// 實線框（取消區變紅時，`border-style: solid`），跟虛線框一樣畫在框裡面。
class _SolidBorder extends CustomPainter {
  _SolidBorder(this.color, this.width, this.radius);

  final Color color;
  final double width;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width;
    canvas.drawRRect(RRect.fromRectAndRadius((Offset.zero & size).deflate(width / 2), Radius.circular(radius)), paint);
  }

  @override
  bool shouldRepaint(_SolidBorder old) => old.color != color || old.width != width || old.radius != radius;
}

/// 對話裡的一張圖（[child]）可以拖進會話：會話畫面收的時候，觸控長按拖起來、滑鼠按著拖（網頁端的 `<img>` 可以拖），拖著時
/// 手指下浮著這張圖（[preview]）。會話畫面不收時照原樣。
Widget dropDraggable(
  BuildContext context, {
  required DraggedImage image,
  required Widget preview,
  required Widget child,
}) {
  if (!SessionDrop.enabledOf(context)) return child;
  // 浮著的圖：手指在中間，淡一點、帶陰影（看得出拿起來了）。
  final shadows = TapTheme.of(context).shadows;
  final feedback = FractionalTranslation(
    translation: const Offset(-0.5, -0.5),
    child: Opacity(
      opacity: 0.85,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(TapSizes.radiusMd),
          boxShadow: shadows.shadowFloat,
        ),
        child: preview,
      ),
    ),
  );
  // 拖著時原本的位置淡下去。
  final dragging = Opacity(opacity: 0.4, child: child);
  if (UiScale.touchOf(context)) {
    return LongPressDraggable<DraggedImage>(
      data: image,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: feedback,
      childWhenDragging: dragging,
      child: child,
    );
  }
  return Draggable<DraggedImage>(
    data: image,
    dragAnchorStrategy: pointerDragAnchorStrategy,
    feedback: feedback,
    childWhenDragging: dragging,
    child: child,
  );
}
