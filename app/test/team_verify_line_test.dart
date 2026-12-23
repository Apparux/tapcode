// 統籌頁驗證小卡（TeamVerifyLine）右對齊與長名稱省略元件測試：
// 驗證名稱、狀態、用時長短不同的多張小卡右側「>」右緣 x 座標完全一致且貼齊卡片右內距，
// 名稱很長時僅省略名稱，狀態、用時與「>」皆不被擠掉。
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/team/team_verify.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/form.dart' show cssPx;
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;

void main() {
  Future<void> pumpCards(WidgetTester tester, {required double width, required bool touch}) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const jobs = [
      TeamVerifyJob(jobId: 'j1', name: '后端测试', status: 'failed', durationMs: 261000),
      TeamVerifyJob(jobId: 'j2', name: 'Flutter 整套测试', status: 'running', durationMs: 0),
      TeamVerifyJob(jobId: 'j3', name: '后端测试', status: 'queued'),
      TeamVerifyJob(jobId: 'j4', name: '非常长的验证项目名称用于确认省略号生效并且不会把右侧状态用时和箭头挤出卡片之外', status: 'failed', durationMs: 754000),
    ];

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
        builder: (context, child) => UiScale(
          touch: touch,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: ColoredBox(
          color: TapColors.light.panelBg,
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: width,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 8,
                  children: [
                    for (final job in jobs)
                      TeamVerifyLine(key: ValueKey('card:${job.jobId}'), job: job, onOpen: (_) {}),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  void assertAligned(WidgetTester tester) {
    final ids = ['j1', 'j2', 'j3', 'j4'];
    final chevronRights = <double>[];

    for (final id in ids) {
      final cardRoot = find.byKey(ValueKey('card:$id'));
      final cardBox = find.descendant(of: cardRoot, matching: find.byType(Container)).first;
      final chevron = find.descendant(
        of: cardRoot,
        matching: find.byWidgetPredicate((w) => w is TapIconView && w.icon == TapIcon.chevronRight),
      );
      expect(chevron, findsOneWidget);

      final ctx = tester.element(cardRoot);
      final k = cssPx(ctx);
      final scale = UiScale.scaleOf(ctx);
      final cardRect = tester.getRect(cardBox);
      final chevronRect = tester.getRect(chevron);
      // 卡片右緣扣除右邊框 k 與水平內距 10 * k（換算至全域座標乘以 UiScale.scaleOf）即為「>」的右緣位置。
      final expectedRight = cardRect.right - (10 * k + k) * scale;
      expect(chevronRect.right, moreOrLessEquals(expectedRight, epsilon: 0.5));
      chevronRights.add(chevronRect.right);
    }

    // 三張長短不同的卡片與超長名稱卡片，「>」右緣 x 座標完全相同。
    for (final right in chevronRights.skip(1)) {
      expect(right, moreOrLessEquals(chevronRights.first, epsilon: 0.5));
    }

    // 超長名稱卡片：名稱確實觸發單行省略，狀態、用時與「>」皆在卡片範圍內且不被擠掉。
    final longCard = find.byKey(const ValueKey('card:j4'));
    final longTextFinder = find.descendant(of: longCard, matching: find.textContaining('非常长的验证项目名称'));
    final longParagraph = tester.renderObject<RenderParagraph>(longTextFinder);
    expect(longParagraph.didExceedMaxLines, isTrue);

    final longBoxRect = tester.getRect(find.descendant(of: longCard, matching: find.byType(Container)).first);
    final statusRect = tester.getRect(find.descendant(of: longCard, matching: find.text('失败')));
    final durationRect = tester.getRect(find.descendant(of: longCard, matching: find.text('12 分 34 秒')));
    expect(statusRect.width, greaterThan(0));
    expect(durationRect.width, greaterThan(0));
    expect(durationRect.right, lessThan(longBoxRect.right));
    expect(tester.takeException(), isNull);
  }

  testWidgets('桌面宽度下多张验证小卡右侧「>」全部贴齐右缘，长名称省略不挤掉状态与用时', (tester) async {
    await pumpCards(tester, width: 720, touch: false);
    assertAligned(tester);
  });

  testWidgets('手机宽度下多张验证小卡右侧「>」全部贴齐右缘，长名称省略不挤掉状态与用时', (tester) async {
    await pumpCards(tester, width: 390, touch: true);
    assertAligned(tester);
  });
}
