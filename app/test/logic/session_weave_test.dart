import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/session_weave.dart';
import 'package:tap_code/logic/yarn.dart';

void main() {
  final dyes = WeaveDyes(dark: false, brand: 0x5E56DE, small: true);

  test('一步一段，花的時間越久越寬', () {
    final ribbon = weaveRibbon(
      const [Stitch(StitchKind.read, ms: 1000), Stitch(StitchKind.edit, ms: 90000), Stitch(StitchKind.run)],
      dyes,
      maxWarps: 200,
    );
    expect(ribbon.spans.length, 3);
    int width(int i) => ribbon.spans[i].right - ribbon.spans[i].left;
    expect(width(1), greaterThan(width(0) * 2));
    expect(width(2), greaterThanOrEqualTo(5));
    expect(ribbon.cells.height, ribbonRows);
    expect(ribbon.cells.width, ribbon.spans.last.right + 2);
    for (var i = 1; i < ribbon.spans.length; i++) {
      expect(ribbon.spans[i].left, ribbon.spans[i - 1].right);
    }
  });

  test('放不下時先壓窄，再把相鄰的幾步併成一段，不超過給的寬度', () {
    final many = [for (var i = 0; i < 400; i++) Stitch(i == 250 ? StitchKind.fail : StitchKind.read, ms: i * 500)];
    for (final width in [40, 120, 200]) {
      final ribbon = weaveRibbon(many, dyes, maxWarps: width);
      expect(ribbon.cells.width, lessThanOrEqualTo(width));
      expect(ribbon.spans.first.first, 0);
      expect(ribbon.spans.last.last, 399);
      // 失敗的那一步不會被併掉
      final failed = ribbon.spans.firstWhere((s) => s.first <= 250 && s.last >= 250);
      final x = failed.left + 1;
      final colors = [for (var y = 1; y < ribbonRows - 1; y++) ribbon.cells.colorAt(x, y)];
      expect(colors, contains(dyes.red.packed), reason: '寬 $width');
    }
  });

  test('沒有步驟也織得出一小段底布', () {
    final ribbon = weaveRibbon(const [], dyes, maxWarps: 100);
    expect(ribbon.cells.width, greaterThan(0));
    expect(ribbon.spans, isEmpty);
    expect(ribbon.spanAt(2), isNull);
  });

  test('同樣的步驟是同一塊布，主題或內容不同就不同', () {
    const a = [Stitch(StitchKind.read, ms: 1000), Stitch(StitchKind.run, ms: 5000)];
    String of(List<Stitch> s, WeaveDyes d) => weaveRibbon(s, d, maxWarps: 100).signature;
    expect(of(a, dyes), of(a, WeaveDyes(dark: false, brand: 0x5E56DE, small: true)));
    expect(of(a, dyes), isNot(of(a, WeaveDyes(dark: true, brand: 0x5E56DE, small: true))));
    expect(of(a, dyes), isNot(of(a.reversed.toList(), dyes)));
  });
}
