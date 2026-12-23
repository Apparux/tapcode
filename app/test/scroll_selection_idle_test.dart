// 閒置選取不應為一般捲動排程幾何刷新；實際選取與自動捲動另由座標回歸驗證。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/scroll_selection.dart';

class _MeasuredSelection extends ScrollSelectionDelegate {
  var refreshes = 0;

  @override
  void layoutDidChange() {
    refreshes++;
    super.layoutDidChange();
  }
}

void main() {
  testWidgets('沒有選取的連續捲動不刷新選取幾何', (tester) async {
    final delegate = _MeasuredSelection();
    final controller = ScrollController();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: ListView.builder(
          controller: controller,
          itemCount: 1000,
          itemExtent: 40,
          itemBuilder: (_, index) => Text('第 $index 行'),
        ),
      ),
    );
    delegate.attach(tester.state<ScrollableState>(find.byType(Scrollable)));
    for (var frame = 1; frame <= 20; frame++) {
      controller.jumpTo(frame * 35);
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(controller.offset, 700);
    expect(delegate.refreshes, 0);
    delegate.dispose();
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });
}
