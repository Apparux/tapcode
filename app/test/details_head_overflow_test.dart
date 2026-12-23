import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/details_panel.dart';
import 'package:tap_code/ui/metric_cards.dart';

import 'login_test.dart' show wrap;
import 'test_now.dart';

void main() {
  testWidgets('右側詳情頂部卡片在極窄寬度與長狀態文字下不溢位且不超出卡片邊框', (tester) async {
    final now = testNow;
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'agent': 'claude',
      'status': 'running',
      'title': '修復詳情狀態文字超出邊框的問題',
      'createdAt': now - 60000,
      'cli': {
        'state': 'idle',
        'shells': true,
        'tasks': [
          {
            'command': 'cargo test --workspace --all-targets -- --nocapture',
            'description': '这是一段特别长的状态说明文字用来验证调窄右边栏宽度时不会超出边框',
            'startedAt': now - 30000,
          },
        ],
      },
    });

    for (final width in [220.0, 260.0, 340.0]) {
      await tester.pumpWidget(
        wrap(
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              height: 600,
              child: DetailsPanel(
                session: session,
                timeline: null,
                git: null,
                outputs: null,
                onChanges: (_) {},
                onFile: (_) {},
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final card = tester.getRect(find.byType(BentoCard).first);
      final statusText = tester.getRect(find.textContaining('这是一段特别长的状态说明文字'));
      expect(statusText.right, lessThanOrEqualTo(card.right));
      expect(statusText.left, greaterThanOrEqualTo(card.left));
    }
  });
}
