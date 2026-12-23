// 設定頁最下面的危險動作（pages/settings/parts.dart 的 DangerAction）：展開的確認框落在畫面外時捲到看得見。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/settings/parts.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;

void main() {
  testWidgets('點了危險動作，確認框捲進畫面', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        ListView(
          children: [
            const SizedBox(height: 800),
            DangerAction(label: '移除这台服务器', confirm: '此设备将不再连接。', busy: false, onConfirm: () {}),
          ],
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.text('移除这台服务器'));
    await tester.pumpAndSettle();
    final view = tester.getRect(find.byType(ListView));
    final cancel = tester.getRect(find.text('取消'));
    expect(cancel.bottom, lessThanOrEqualTo(view.bottom));
    expect(find.text('此设备将不再连接。'), findsOneWidget);
    expect(tester.getRect(find.text('此设备将不再连接。')).top, greaterThanOrEqualTo(view.top));
  });
}
