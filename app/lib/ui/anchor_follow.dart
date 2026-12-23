// 跟著對話裡按鈕的小框（「复制为图片」、這一輪的用量）：打開時接上對話的捲動與按鍵，照 logic/anchor_follow.dart 判斷要不要
// 收起（對應網頁端 web/src/anchorFollow.ts 的 useAnchorFollow）。
// - 使用者自己捲動對話（拖動、滾輪、觸控板：ScrollPosition 的 userScrollDirection 不是 idle；或剛按了會捲動的鍵）：收起。
// - 程式調整捲動位置（跳到某一輪、回到最新、清單校正）：照舊開著，小框由 FloatPortal 同一格跟著按鈕；按鈕捲出對話的可視
//   範圍才收起。
// - Esc：收起；輸入框握著焦點時也一樣，而且不讓 Esc 傳到輸入卡去中斷 CLI。
// 點外面、視窗大小變了、會話切走了由小框自己收起。
import 'package:clock/clock.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../logic/anchor_follow.dart';
import 'key_focus.dart' show focusOnButton;

class AnchorFollow {
  AnchorFollow({required this.onClose});

  /// 要收起時叫（小框的 onClose）。
  final VoidCallback onClose;

  BuildContext? _anchor;
  ScrollPosition? _scroll;
  BuildContext? _viewport;
  DateTime? _keyAt;

  /// 小框打開了：[anchor] 是掛在按鈕上的那個元件（它的大小就是按鈕的）。
  void attach(BuildContext anchor) {
    if (_anchor != null) return;
    _anchor = anchor;
    FocusManager.instance.addEarlyKeyEventHandler(_key);
    final scrollable = Scrollable.maybeOf(anchor);
    _viewport = scrollable?.context;
    _scroll = scrollable?.position;
    _scroll?.addListener(_scrolled);
  }

  /// 小框收起了（或拆掉了）。
  void detach() {
    if (_anchor == null) return;
    FocusManager.instance.removeEarlyKeyEventHandler(_key);
    _scroll?.removeListener(_scrolled);
    _scroll = null;
    _viewport = null;
    _anchor = null;
    _keyAt = null;
  }

  /// 這一格排好之後要看按鈕還在不在可視範圍裡（同一格捲了好幾次只看一次）。
  var _checking = false;

  void _scrolled() {
    final scroll = _scroll;
    if (scroll == null || _anchor == null || !scroll.hasPixels) return;
    // 誰捲的要在通知的當下看：拖動、滾輪的那一格 userScrollDirection 不是 idle，之後回到 idle。
    final keyed = _keyAt != null && clock.now().difference(_keyAt!) < keyScrollWindow;
    if (scroll.userScrollDirection != ScrollDirection.idle || keyed) {
      onClose();
      return;
    }
    // 程式捲的：捲動的通知在排版之前，按鈕還在舊的位置。這一格排好了再量（被捲出去的那一項可能還留在快取裡）。
    if (_checking) return;
    _checking = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _checking = false;
      final anchor = _anchor;
      final viewport = _viewport;
      if (anchor == null || viewport == null) return;
      if (closesOnScroll(user: false, anchor: _rectOf(anchor), viewport: _rectOf(viewport))) onClose();
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  KeyEventResult _key(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      onClose();
      return KeyEventResult.handled;
    }
    final keys = HardwareKeyboard.instance;
    // 焦點在按鈕上時空白鍵是按下它，不捲動（ui/key_focus.dart）。
    final target = _focusedUnder((element) => element is StatefulElement && element.state is TextInputClient)
        ? KeyTarget.editable
        : focusOnButton()
        ? KeyTarget.control
        : KeyTarget.other;
    if (keyScrolls(
      event.logicalKey,
      target,
      ctrl: keys.isControlPressed,
      meta: keys.isMetaPressed,
      alt: keys.isAltPressed,
    )) {
      _keyAt = clock.now();
    }
    return KeyEventResult.ignored;
  }
}

/// 元件在畫面上的範圍；還沒排版、已經拆掉的是空的。
Rect _rectOf(BuildContext context) {
  if (!context.mounted) return Rect.zero;
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.attached || !box.hasSize) return Rect.zero;
  return box.localToGlobal(Offset.zero) & box.size;
}

/// 焦點所在的元件往上找得到符合 [test] 的元件（ui/keyboard_bar.dart 的同一個做法）：焦點的元件剛被拿掉、還沒收掉的那一格
/// 往上找會觸發除錯時的斷言，當成找不到。
bool _focusedUnder(bool Function(Element element) test) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null || !context.mounted) return false;
  var found = false;
  try {
    context.visitAncestorElements((element) {
      found = test(element);
      return !found;
    });
  } on FlutterError {
    return false;
  }
  return found;
}
