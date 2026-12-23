// 這一輪的成果（TurnOutcome）：結論怎麼寫（搬自 web/src/TurnOutcome.tsx 的 outcomeTests，網頁端沒有測試，案例照它的每個分支）、
// 點卡片打開交付卡、點「改动」看改動、無障礙的名稱，以及截圖（淺色、深色）。
// 截圖只截摘要那一塊：六種結論由上往下排，每一格 402 寬、左右各留 12（對話清單的留白）、上留 12、下留 20（放得下陰影），
// 跟網頁端參考圖一格一樣大，底色照主題。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/turn_result.dart';
import 'package:tap_code/pages/session/turn_outcome.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'golden_tones.dart';
import 'login_test.dart' show phone, wrap;

const passFiles = RoundOutcome(
  files: 2,
  added: 6,
  removed: 3,
  tests: TestStatus.pass,
  suites: 1,
  failing: 0,
  counts: (passed: 12, failed: 0, total: 12),
);
const passPlain = RoundOutcome(files: 0, added: 0, removed: 0, tests: TestStatus.pass, suites: 1, failing: 0);
const failFiles = RoundOutcome(
  files: 1,
  added: 3,
  removed: 1,
  tests: TestStatus.fail,
  suites: 1,
  failing: 1,
  counts: (passed: 11, failed: 1, total: 12),
);
const failSuites = RoundOutcome(files: 0, added: 0, removed: 0, tests: TestStatus.fail, suites: 2, failing: 1);
const runningFiles = RoundOutcome(files: 3, added: 120, removed: 48, tests: TestStatus.running, suites: 1, failing: 0);
const noneFiles = RoundOutcome(files: 12, added: 1024, removed: 768, tests: TestStatus.none, suites: 0, failing: 0);

/// 跟網頁端參考圖同一組（名稱同 measure-outcome.mjs 的 variants）：有改檔案的都有「改动」。
const variants = [passFiles, passPlain, failFiles, failSuites, runningFiles, noneFiles];

const shot = ValueKey('turn-outcome-shot');

Widget cells(List<RoundOutcome> list) => Align(
  alignment: Alignment.topCenter,
  child: RepaintBoundary(
    key: shot,
    child: Builder(
      builder: (context) => ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: SizedBox(
          width: 402,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final outcome in list)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 20),
                  child: TurnOutcome(outcome: outcome, onOpen: () {}, onChanges: outcome.files > 0 ? () {} : null),
                ),
            ],
          ),
        ),
      ),
    ),
  ),
);

void main() {
  test('結論怎麼寫：一套寫個數、好幾套寫套數，沒跑完、沒跑測試各有說法', () {
    expect(outcomeTests(passFiles), '12 个测试通过');
    expect(outcomeTests(passPlain), '测试通过');
    expect(
      outcomeTests(const RoundOutcome(files: 0, added: 0, removed: 0, tests: TestStatus.pass, suites: 3, failing: 0)),
      '3 套测试通过',
    );
    expect(outcomeTests(failFiles), '1 个测试未通过');
    expect(outcomeTests(failSuites), '1/2 套测试未通过');
    expect(
      outcomeTests(const RoundOutcome(files: 0, added: 0, removed: 0, tests: TestStatus.fail, suites: 1, failing: 1)),
      '测试未通过',
    );
    expect(outcomeTests(runningFiles), '测试没有跑完');
    expect(outcomeTests(noneFiles), '未验证（没有跑测试）');
  });

  for (final brightness in lightOnly) {
    testWidgets('六種結論（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(cells(variants), brightness));
      // 沒跑完的徽章一直轉，等不到靜止：推到整秒（轉了整圈，圖示是正的）。
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/turn_outcome_${brightness.name}.png'));
    });
  }

  testWidgets('點卡片打開交付卡，點「改动」看改動；沒改檔案時沒有「改动」', (tester) async {
    await phone(tester);
    var opened = 0;
    var changes = 0;
    await tester.pumpWidget(
      wrap(
        Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: TurnOutcome(outcome: passFiles, onOpen: () => opened++, onChanges: () => changes++),
          ),
        ),
        Brightness.light,
      ),
    );
    expect(find.text('12 个测试通过'), findsOneWidget);
    expect(find.text('2 个文件'), findsOneWidget);
    expect(find.text('+6'), findsOneWidget);
    expect(find.text('−3'), findsOneWidget);
    await tester.tap(find.text('12 个测试通过'));
    expect((opened, changes), (1, 0));
    await tester.tap(find.text('改动'));
    expect((opened, changes), (1, 1));

    await tester.pumpWidget(
      wrap(
        Center(
          child: TurnOutcome(outcome: passPlain, onOpen: () => opened++),
        ),
        Brightness.light,
      ),
    );
    expect(find.text('测试通过'), findsOneWidget);
    expect(find.text('改动'), findsNothing);
    // 只跑了測試、沒改檔案：只有標題那一行。
    expect(find.textContaining('个文件'), findsNothing);
  });

  testWidgets('無障礙的名稱：整張「这一轮的成果」，卡片寫結論與改動，「查看改动」', (tester) async {
    await phone(tester);
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(wrap(cells([passFiles]), Brightness.light));
    expect(find.bySemanticsLabel('这一轮的成果'), findsOneWidget);
    expect(find.bySemanticsLabel('打开交付卡：12 个测试通过，2 个文件 +6 −3'), findsOneWidget);
    expect(find.bySemanticsLabel('查看改动'), findsOneWidget);
    await tester.pumpWidget(wrap(cells([failSuites]), Brightness.light));
    expect(find.bySemanticsLabel('打开交付卡：1/2 套测试未通过'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('位置與大小照網頁端量的（手機深色「12 个测试通过」那張，容許 1）', (tester) async {
    await phone(tester);
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(wrap(cells([passFiles]), Brightness.dark));
    final card = tester.getRect(find.byType(TurnOutcome));
    Rect at(Finder finder) => tester.getRect(finder).shift(-card.topLeft);
    void near(Rect rect, Rect expected) {
      for (final (actual, want) in [
        (rect.left, expected.left),
        (rect.top, expected.top),
        (rect.width, expected.width),
        (rect.height, expected.height),
      ]) {
        expect(actual, closeTo(want, 1), reason: '$rect ≠ $expected');
      }
    }

    // 網頁端 outcome-dark 的 section 在 (12, 331.2)，下面都減掉它。
    expect(card.size, const Size(378, 66));
    near(at(find.bySemanticsLabel('打开交付卡：12 个测试通过，2 个文件 +6 −3')), const Rect.fromLTWH(5, 5, 291.9, 56));
    near(at(find.byType(TapIconView).first), const Rect.fromLTWH(22, 24, 18, 18));
    // 字的寬度跟著字型走（測試裡是 Noto Sans CJK，網頁端參考圖是 Linux 的 Chromium），只比起點與行高。
    final title = at(find.text('12 个测试通过'));
    expect(title.left, closeTo(61, 1));
    expect(title.top, closeTo(14.4, 1));
    expect(title.height, closeTo(16.9, 1));
    expect(at(find.text('2 个文件')).top, closeTo(35.3, 1));
    near(at(find.bySemanticsLabel('查看改动')), const Rect.fromLTWH(300.9, 13, 70.1, 40));
    handle.dispose();
  });

  // 網頁端電腦版（measure.mjs 的 turn 情境，share-round 那一輪「测试通过、1 个文件 +2 −1」）：section [377.9,536.9 786.2×65.7]、
  // 卡片本身 [382.9,541.9 673.2×55.7]、徽章 [390.9,551.8 36×36]、「›」[1034.1,561.8 16×16]、「查看改动」[1060.1,553.8 97×32]。
  testWidgets('電腦（滑鼠操作）：固定的 CSS 像素照 desktopPx 換算，位置與大小照網頁端量的', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const round = RoundOutcome(files: 1, added: 2, removed: 1, tests: TestStatus.pass, suites: 1, failing: 0);
    await tester.pumpWidget(
      wrap(
        UiScale(
          touch: false,
          child: Align(
            alignment: Alignment.topLeft,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(377.9 * desktopPx, 536.9 * desktopPx, 0, 0),
              child: SizedBox(
                width: 786.2 * desktopPx,
                child: TurnOutcome(outcome: round, touch: false, onOpen: () {}, onChanges: () {}),
              ),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    final card = tester.getRect(find.byType(TurnOutcome));
    expect(card.left, closeTo(377.9, 0.1));
    expect(card.width, closeTo(786.2, 0.1));
    // 行高取整數（標題 18.2、統計 17.5 畫成 18.3、17.2）：高差不到 0.5。
    expect(card.height, closeTo(65.7, 0.5));
    final main = tester.getRect(find.bySemanticsLabel('打开交付卡：测试通过，1 个文件 +2 −1'));
    expect(main.left, closeTo(382.9, 0.1));
    expect(main.top, closeTo(541.9, 0.1));
    expect(main.height, closeTo(55.7, 0.5));
    final badge = find.byWidgetPredicate(
      (widget) => widget is Container && widget.constraints?.maxWidth == 36 * desktopPx,
    );
    expect(tester.getRect(badge).left, closeTo(390.9, 0.1));
    expect(tester.getRect(badge).width, closeTo(36, 0.01));
    final chevron = find.descendant(
      of: find.byType(TurnOutcome),
      matching: find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == TapIcon.chevronRight),
    );
    expect(tester.getRect(chevron).width, closeTo(16, 0.01));
    expect(tester.getRect(chevron).right, closeTo(1034.1 + 16, 0.1));
    final diff = tester.getRect(find.bySemanticsLabel('查看改动'));
    expect(diff.height, closeTo(32, 0.01));
    expect(diff.right, closeTo(1060.1 + 97, 0.1));
    // 「查看改动」的寬照字（13 的「查看改动」加圖示 15、隔 6、左右 11 13）：測試的字型跟網頁端的差不到 1。
    expect(diff.width, closeTo(97, 1));
    expect(diff.center.dy, closeTo(card.center.dy, 0.1));
  });

  testWidgets('按下卡片時淡一下（0.7），放開回來', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(cells([passPlain]), Brightness.light));
    Opacity faded() =>
        tester.widget<Opacity>(find.ancestor(of: find.text('测试通过'), matching: find.byType(Opacity)).first);
    expect(faded().opacity, 1);
    final gesture = await tester.startGesture(tester.getCenter(find.text('测试通过')));
    await tester.pump();
    expect(faded().opacity, 0.7);
    await gesture.up();
    await tester.pump();
    expect(faded().opacity, 1);
  });
}
