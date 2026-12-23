// 會話欄把正在看的那一列捲進看得到的地方，要捲多少（logic/scroll_reveal.dart）：照 web/src/Sidebar.tsx 的
// `useEffect(…, [activeId])`（網頁端是內嵌在元件裡的，沒有 vitest 案例，這裡照它的算法寫）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/scroll_reveal.dart';

void main() {
  test('捲多少：在下面看不到時下緣離底 8，在上面看不到時上緣離頂 8，看得到就不動，不超出能捲的範圍', () {
    // 看得到的範圍 500 高，現在捲在 100。
    expect(revealOffset(pixels: 100, top: 520, height: 30, view: 500, margin: 8, max: 2000), 100 + 520 + 30 - 500 + 8);
    expect(revealOffset(pixels: 100, top: -40, height: 30, view: 500, margin: 8, max: 2000), 100 - 40 - 8);
    expect(revealOffset(pixels: 100, top: 0, height: 30, view: 500, margin: 8, max: 2000), isNull);
    expect(revealOffset(pixels: 100, top: 470, height: 30, view: 500, margin: 8, max: 2000), isNull);
    // 只剩一點點看不到也捲（網頁端照 offsetHeight 算）。
    expect(revealOffset(pixels: 0, top: 471, height: 30, view: 500, margin: 8, max: 2000), 9);
    // 不超出能捲的範圍：最上面捲不到負的，最下面停在 max。
    expect(revealOffset(pixels: 4, top: -10, height: 30, view: 500, margin: 8, max: 2000), 0);
    expect(revealOffset(pixels: 1990, top: 600, height: 30, view: 500, margin: 8, max: 2000), 2000);
    expect(revealOffset(pixels: 2000, top: 600, height: 30, view: 500, margin: 8, max: 2000), isNull);
  });
}
