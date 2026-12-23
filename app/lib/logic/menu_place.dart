// 選單擺在哪、返回列寫什麼（右鍵選單、從按鈕拉出來的選單共用）。對應 web/src/menuPlace.ts（逐行搬）。
// App 沒有網頁端「固定定位比量到的位置多捲了一段」的問題（Flutter 的座標就是畫面上的位置），呼叫時 `shift` 給 0；
// 參數照留著，測試的案例才能原樣搬過來。

/// 選單擺在哪：貼著哪一邊（換層時寬高變了，貼著的那一邊不動）。
class MenuPlace {
  const MenuPlace({this.left, this.right, this.top, this.bottom});

  final double? left;
  final double? right;
  final double? top;
  final double? bottom;

  MenuPlace merge(MenuPlace other) => MenuPlace(
    left: left ?? other.left,
    right: right ?? other.right,
    top: top ?? other.top,
    bottom: bottom ?? other.bottom,
  );

  @override
  bool operator ==(Object other) =>
      other is MenuPlace && other.left == left && other.right == right && other.top == top && other.bottom == bottom;

  @override
  int get hashCode => Object.hash(left, right, top, bottom);

  @override
  String toString() => 'MenuPlace(left: $left, right: $right, top: $top, bottom: $bottom)';
}

/// 照選單的大小決定擺在哪、貼著哪一邊：右邊放得下就從 x 往右（左緣貼著 x），放不下時下拉選單貼著範圍的右緣、
/// 其他的翻到 x 的左邊（右緣貼著 x）；下面放得下就從 y 往下，放不下就翻到上面，底邊貼著 `flipY`（按鈕的上緣），
/// 上面也放不下就貼著畫面頂端。`area` 是左右的範圍（畫面，或打開它的抽屜）；`view` 是畫面的寬高（right、bottom
/// 從這裡算）；`visible` 是看得到的上下範圍（沒給就是整個畫面）。
MenuPlace placeMenu({
  required double x,
  required double y,
  required double width,
  required double height,
  double? flipY,
  bool dropdown = false,
  required ({double left, double right}) area,
  required ({double width, double height}) view,
  ({double top, double bottom})? visible,
  double shift = 0,
  double margin = 8,
}) {
  final range = visible ?? (top: 0.0, bottom: view.height);
  final left = x > area.left + margin ? x : area.left + margin;
  final MenuPlace horizontal = left + width + margin <= area.right
      ? MenuPlace(left: left)
      : dropdown || x - width < area.left + margin
      ? width + 2 * margin <= area.right - area.left
            ? MenuPlace(right: view.width - area.right + margin)
            : MenuPlace(left: area.left + margin)
      : MenuPlace(right: view.width - x);
  final edge = flipY ?? y;
  final MenuPlace vertical = y + height + margin <= range.bottom
      ? MenuPlace(top: y + shift)
      : edge - height >= range.top + margin
      ? MenuPlace(bottom: view.height - (edge + shift))
      : MenuPlace(top: range.top + margin + shift);
  return horizontal.merge(vertical);
}

/// 返回列左邊寫的上一層名稱：沒有名稱或超過四個字（標題會被擠掉）時寫「返回」。
String backLabel(String? back) => back != null && back.isNotEmpty && back.runes.length <= 4 ? back : '返回';
