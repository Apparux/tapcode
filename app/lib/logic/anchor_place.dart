// 從膠囊旁彈出的小框放在哪（選項選單、之後從膠囊打開的 CLI 選單共用）。對應 web/src/anchorPlace.ts（逐行搬）。
// App 沒有網頁端「固定定位比量到的位置多捲了一段」的問題（Flutter 的座標就是畫面上的位置），呼叫時 `shift` 給 0；
// 參數照留著，測試的案例才能原樣搬過來。
import 'dart:math' as math;

/// 從籌碼旁彈出的小框的位置（固定定位的座標）與最大高度；`down` 是往籌碼下方展開。
class AnchorPlace {
  const AnchorPlace({required this.left, required this.top, required this.height, required this.down});

  final double left;
  final double top;
  final double height;
  final bool down;

  @override
  bool operator ==(Object other) =>
      other is AnchorPlace && other.left == left && other.top == top && other.height == height && other.down == down;

  @override
  int get hashCode => Object.hash(left, top, height, down);

  @override
  String toString() => 'AnchorPlace(left: $left, top: $top, height: $height, down: $down)';
}

const _margin = 8.0;
const _gap = 6.0;

/// 從籌碼旁彈出的小框放在哪（選項選單、從籌碼打開的 CLI 選單共用）：預設在籌碼上方、左緣對齊，不超出
/// 看得到的範圍；上方放不下而下方比較寬才往下。
///
/// `rect`、`visible` 是 getBoundingClientRect 的座標，`shift` 是固定定位比它多出多少（viewport.ts 的
/// fixedShift）：iPhone 鍵盤打開、頁面跟著捲動時，量到的位置照看得到的那一段算，固定定位卻照整頁算，差了
/// 捲動的量（主畫面 App 裡是一個鍵盤高）。必須換算，否則鍵盤開著時審批模式、模型的選單會偏離按鈕
/// （飄到螢幕頂端、收起鍵盤後才回到原位）。傳回固定定位的座標。
AnchorPlace anchorPlace({
  /// 籌碼的位置。
  required ({double top, double bottom, double left}) rect,

  /// 小框內容的高度與小框的寬度。
  required double natural,
  required double width,

  /// 看得到的上下範圍（viewport.ts 的 visibleRange）。
  required ({double top, double bottom}) visible,
  required double shift,

  /// 版面的寬度。
  required double clientWidth,
}) {
  final first = visible.top + _margin;
  final last = math.max(first, visible.bottom - _margin);
  final upEdge = (rect.top - _gap).clamp(first, last);
  final downEdge = (rect.bottom + _gap).clamp(first, last);
  final above = upEdge - first;
  final below = last - downEdge;
  final down = above < math.min(natural, 240.0) && below > above;
  // 最小高度不能蓋住系統區域；鍵盤與橫向短視窗都可能只剩不到 120。
  final height = math.min(natural, down ? below : above);
  final left = math.min(math.max(_margin, rect.left), clientWidth - width - _margin);
  final top = down ? downEdge : upEdge - height;
  return AnchorPlace(left: left, top: top + shift, height: height, down: down);
}
