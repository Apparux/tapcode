// iOS 的拼音鍵盤組字時，在字母之間插入 U+2006（六分之一空格）分隔音節（畫面上的「ni hao」）。選了候選字或按換行鍵
// 確認時，系統把整段換掉，不會留下分隔字元；但字還沒選定就失去焦點（點「收起键盘」、點別處）時，EditableText 只
// clearComposing，帶分隔字元的組字會原樣留在欄位裡（例如「o\u2006n」）。原生的輸入框
// 這時留下的是字母本身。
//
// 兩道處理：
// - 手指在有焦點的輸入框以外按下時（點「收起键盘」、點空白處、點按鈕、點另一個輸入框），先把組字確認成拿掉分隔字元
//   的字母。按下比點按與焦點變化都早：頁面「離開輸入框就存」的監聽比 EditableText 的 clearComposing 先跑，等到
//   clearComposing 才清就已經存進去了。
// - 不是手指造成的失去焦點（換頁時收起、程式呼叫 unfocus）：組字範圍沒換字就結束時，拿掉當時範圍裡的分隔字元。
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderMetaData;
import 'package:flutter/widgets.dart';

const _separator = '\u2006';
const _skipCommitToken = Object();

/// 包住點擊時不應由 [ImeCommit] 在 PointerDown 階段提前改寫草稿的浮層（例如輸入卡上方的斜杠與 `@` 補全候選清單），
/// 避免組字未確認前搶改草稿導致候選列重建或吃掉點擊。
class ImeCommitSkip extends StatelessWidget {
  const ImeCommitSkip({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      MetaData(metaData: _skipCommitToken, behavior: HitTestBehavior.translucent, child: child);
}

/// 這段值當成「確認了組字」時的文字：組字範圍裡的分隔字元拿掉，範圍外的照舊。
String committedText(TextEditingValue value) {
  final range = value.composing;
  if (!range.isValid || range.isCollapsed || range.end > value.text.length) return value.text;
  final inside = range.textInside(value.text);
  if (!inside.contains(_separator)) return value.text;
  return range.textBefore(value.text) + inside.replaceAll(_separator, '') + range.textAfter(value.text);
}

/// 組字範圍沒換字就結束（[before] 在組字、[after] 不在組字、文字一樣）：傳回拿掉範圍裡分隔字元的值，游標跟著往前挪；
/// 不是這種情況傳回 null。
TextEditingValue? settleComposing(TextEditingValue before, TextEditingValue after) {
  final range = before.composing;
  if (!range.isValid || range.isCollapsed || range.end > before.text.length) return null;
  if (after.composing.isValid && !after.composing.isCollapsed) return null;
  if (after.text != before.text) return null;
  final text = committedText(before);
  if (text == after.text) return null;
  int shift(int offset) {
    if (offset < 0 || offset <= range.start) return offset;
    final end = offset < range.end ? offset : range.end;
    final head = after.text.substring(range.start, end);
    return offset - (head.length - head.replaceAll(_separator, '').length);
  }

  final selection = after.selection;
  return TextEditingValue(
    text: text,
    selection: selection.isValid
        ? selection.copyWith(baseOffset: shift(selection.baseOffset), extentOffset: shift(selection.extentOffset))
        : selection,
  );
}

/// 在 App 啟動時裝一次：每個拿到焦點的輸入框都看著，組字沒換字就結束時清掉分隔字元。
abstract final class ImeCommit {
  static var _installed = false;

  /// 正在看著的輸入框（同一個不掛兩次）。
  static final _watched = Expando<bool>();

  static void install() {
    if (_installed) return;
    _installed = true;
    FocusManager.instance.addListener(_onFocus);
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
  }

  /// 有焦點的輸入框正在組字、手指按在它外面：先確認組字（字母本身，不帶分隔字元）。按在輸入框裡面是移游標、選字，
  /// 交給系統。
  static void _onPointer(PointerEvent event) {
    if (event is! PointerDownEvent) return;
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null || !context.mounted) return;
    final state = context.findAncestorStateOfType<EditableTextState>();
    if (state == null || !state.mounted) return;
    final controller = state.widget.controller;
    final value = controller.value;
    final fixed = settleComposing(value, value.copyWith(composing: TextRange.empty));
    if (fixed == null) return;
    final box = state.renderEditable;
    if (box.attached && box.hasSize && (Offset.zero & box.size).contains(box.globalToLocal(event.position))) return;
    final hit = HitTestResult();
    WidgetsBinding.instance.hitTestInView(hit, event.position, event.viewId);
    for (final entry in hit.path) {
      final target = entry.target;
      if (target is RenderMetaData && identical(target.metaData, _skipCommitToken)) return;
    }
    controller.value = fixed;
  }

  static void _onFocus() {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null || !context.mounted) return;
    final state = context.findAncestorStateOfType<EditableTextState>();
    if (state == null) return;
    final controller = state.widget.controller;
    final node = state.widget.focusNode;
    if (_watched[controller] == true) return;
    _watched[controller] = true;
    var last = controller.value;
    late final VoidCallback listener;
    listener = () {
      final now = controller.value;
      final fixed = settleComposing(last, now);
      last = fixed ?? now;
      if (fixed != null) {
        // 會再通知一次（帶著清好的值），下面的判斷在那一次做。
        controller.value = fixed;
        return;
      }
      // 失去焦點、也不在組字：不再看著（之後再拿到焦點時重新掛上）。只在這裡移除：這時控制器一定還沒 dispose。
      final composing = now.composing.isValid && !now.composing.isCollapsed;
      if (!node.hasFocus && !composing) {
        controller.removeListener(listener);
        _watched[controller] = null;
      }
    };
    controller.addListener(listener);
  }
}
