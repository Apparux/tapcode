// 跟著對話裡按鈕的小框（「复制为图片」、這一輪的用量）什麼時候因為捲動、按鍵收起：對應網頁端 web/src/anchorFollow.ts。
// 使用者自己捲動（拖動、滾輪、觸控板、會捲動的按鍵）或按鈕捲出對話的可視範圍時收起；程式調整捲動位置（跳到某一輪、
// 回到最新、清單校正）時照舊開著，小框跟著按鈕。畫面上怎麼接在
// lib/ui/anchor_follow.dart；測試在 test/logic/anchor_follow_test.dart（按鍵那幾項搬自網頁端 anchorFollow.test.ts）。
import 'dart:ui' show Rect;

import 'package:flutter/services.dart' show LogicalKeyboardKey;

/// 按鍵落在哪種元件上：輸入框（方向鍵移游標）、按鈕（空白鍵按下它）、其他。
enum KeyTarget { editable, control, other }

/// 會捲動對話的按鍵（空白鍵另外看）。
final _scrollKeys = {
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.pageUp,
  LogicalKeyboardKey.pageDown,
  LogicalKeyboardKey.home,
  LogicalKeyboardKey.end,
};

/// 這次按鍵會不會捲動對話（網頁端的 keyScrolls）：在輸入框裡不會；空白鍵在按鈕上是按下它，帶 Ctrl、⌘、Alt 時也不捲。
bool keyScrolls(LogicalKeyboardKey key, KeyTarget target, {bool ctrl = false, bool meta = false, bool alt = false}) {
  if (target == KeyTarget.editable) return false;
  if (key == LogicalKeyboardKey.space) return target == KeyTarget.other && !ctrl && !meta && !alt;
  return _scrollKeys.contains(key);
}

/// 按了會捲動的鍵之後這麼久之內的捲動算使用者自己捲的（鍵盤的捲動由 ScrollAction 經程式捲過去，看不出是誰捲的）。
const keyScrollWindow = Duration(milliseconds: 600);

/// 對話捲動之後小框要不要收起：使用者自己捲的（[user]）收起；程式捲的，按鈕（[anchor]）還跟對話的可視範圍（[viewport]）
/// 有交集就不收、小框跟著按鈕，捲出去了（或沒有大小：被拿掉）才收（網頁端的 anchorShown）。
bool closesOnScroll({required bool user, required Rect anchor, required Rect viewport}) =>
    user || anchor.isEmpty || !anchor.overlaps(viewport);
