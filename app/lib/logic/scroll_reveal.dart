// 換了正在看的會話之後，會話欄把那一列捲進看得到的地方（已經看得到就不動，只捲會話欄自己）。對應 web/src/Sidebar.tsx
// 的 `useEffect(…, [activeId])`：那一列在上面看不到時，捲到它的上緣離頂端 8；在下面看不到時，捲到它的下緣離底端 8。

/// [top] 是那一列的上緣離看得到的範圍上緣多遠（在上面看不到時是負的），[height] 是那一列的高，[view] 是看得到的範圍
/// 多高，[margin] 是留的空隙（網頁端 8px）。傳回要捲到哪（從現在的 [pixels] 加減，限在 [min]、[max] 之間）；不必捲
/// 時傳回 null。
double? revealOffset({
  required double pixels,
  required double top,
  required double height,
  required double view,
  required double margin,
  double min = 0,
  double max = double.infinity,
}) {
  final double target;
  if (top < 0) {
    target = pixels + top - margin;
  } else if (top + height > view) {
    target = pixels + top + height - view + margin;
  } else {
    return null;
  }
  final clamped = target.clamp(min, max).toDouble();
  return clamped == pixels ? null : clamped;
}
