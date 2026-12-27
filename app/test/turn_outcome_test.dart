// 一輪做完那一行的零件（pages/session/turn_outcome.dart）：測試結論怎麼寫、六種結論在對話裡的樣子與點了做什麼、折行的排版。
// 整行的排法（按鈕、滑過才出現、電腦與手機的大小）見 turn_footer_test.dart。
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/turn_result.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_outcome.dart';
import 'package:tap_code/theme/theme.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;
import 'turn_footer_test.dart' show at, label, today;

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

/// 一步：[ok] 是 null 時還沒有結果。
typedef Did = ({String tool, String on, bool? ok, String text, int added, int removed});
Did edit(String path, int added, int removed) =>
    (tool: 'Edit', on: path, ok: true, text: 'ok', added: added, removed: removed);
Did run(String command, bool? ok, [String text = '']) =>
    (tool: 'Bash', on: command, ok: ok, text: text, added: 0, removed: 0);

/// 一輪：提問、[steps]、回覆、一輪結束。
List<TranscriptEvent> turn(String id, int minute, String ask, List<Did> steps) => [
  UserEvent(uuid: 'u$id', at: at(9, minute), text: ask),
  for (final (index, step) in steps.indexed) ...[
    ToolEvent(uuid: 't$id$index', at: at(9, minute, index * 2), id: '$id-$index', name: step.tool, summary: step.on),
    if (step.ok case final ok?)
      ResultEvent(
        uuid: 'r$id$index',
        at: at(9, minute, index * 2 + 1),
        id: '$id-$index',
        ok: ok,
        text: step.text,
        added: step.added,
        removed: step.removed,
      ),
  ],
  AssistantEvent(uuid: 'a$id', at: at(9, minute, 40), text: '已完成。', model: 'claude-opus-5-5'),
  TurnEvent(at: at(9, minute, 41), ms: 41000, cost: 0.21),
];

/// 六種結論各一輪：通過並改了檔案、只跑測試、未通過、兩套裡一套未通過、測試沒有跑完、改了檔案沒有跑測試。
List<TranscriptEvent> variants() => [
  ...turn('1', 0, '修正侧栏', [edit('a.ts', 4, 2), edit('b.ts', 2, 1), run('npm test', true, '12 passed (3.2s)')]),
  ...turn('2', 1, '再跑一次测试', [run('npm test', true, 'ok')]),
  ...turn('3', 2, '改排序', [edit('c.ts', 3, 1), run('npm test', false, '1 failed\n11 passed (3.4s)')]),
  ...turn('4', 3, '两边都跑', [run('npm test', true, 'ok'), run('cargo test', false, 'error')]),
  ...turn('5', 4, '重构', [edit('d.ts', 120, 48), run('npm test', null)]),
  ...turn('6', 5, '改文案', [edit('e.md', 1024, 768)]),
];

Widget chat(List<TranscriptEvent> events, {ValueChanged<String>? onResult, ValueChanged<String>? onChanges}) => Builder(
  builder: (context) => ColoredBox(
    color: TapTheme.colorsOf(context).bg,
    child: Conversation(
      feed: Fixed(events),
      agent: 'claude',
      live: false,
      onMissing: (_) {},
      onResult: onResult ?? (_) {},
      onTurnChanges: onChanges ?? (_) {},
    ),
  ),
);

/// 六輪一次放得下的高度。
Future<void> tall(WidgetTester tester) async {
  await phone(tester);
  tester.view.physicalSize = const Size(390 * 3, 1900 * 3);
}

Future<void> show(WidgetTester tester, Widget child, [Brightness brightness = Brightness.light]) =>
    withClock(Clock.fixed(today), () async {
      await tester.pumpWidget(wrap(child, brightness));
      await tester.pumpAndSettle();
    });

void main() {
  test('測試那一段怎麼寫：一套寫項數、好幾套寫套數，沒跑完、沒跑測試各有說法', () {
    expect(outcomeTests(passFiles), '测试 12 项通过');
    expect(outcomeTests(passPlain), '测试通过');
    expect(
      outcomeTests(const RoundOutcome(files: 0, added: 0, removed: 0, tests: TestStatus.pass, suites: 3, failing: 0)),
      '3 套测试通过',
    );
    expect(outcomeTests(failFiles), '测试 1 项未通过');
    expect(outcomeTests(failSuites), '1/2 套测试未通过');
    expect(
      outcomeTests(const RoundOutcome(files: 0, added: 0, removed: 0, tests: TestStatus.fail, suites: 1, failing: 1)),
      '测试未通过',
    );
    expect(outcomeTests(runningFiles), '测试尚未结束');
    expect(outcomeTests(noneFiles), '未运行测试');
  });

  testWidgets('六種結論：改了幾個檔案、增減、測試各寫各的；沒有改檔案的一輪沒有「改了」與「查看改动」', (tester) async {
    await tall(tester);
    await show(tester, chat(variants()));
    for (final text in [
      '改了 2 个文件\u3000+6 −3',
      '改了 1 个文件\u3000+3 −1',
      '改了 1 个文件\u3000+120 −48',
      '改了 1 个文件\u3000+1024 −768',
    ]) {
      expect(find.text(text, findRichText: true), findsOneWidget, reason: text);
    }
    for (final text in ['测试 12 项通过', '测试通过', '测试 1 项未通过', '1/2 套测试未通过', '测试尚未结束', '未运行测试']) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    // 四輪改了檔案。
    expect(find.text('查看改动'), findsNWidgets(4));
  });

  testWidgets('增減用標準的綠與紅，測試沒過是紅字；通過的不上色', (tester) async {
    await tall(tester);
    await show(tester, chat(variants()));
    const c = TapColors.light;
    final spans = <String, Color?>{};
    tester.widget<RichText>(find.text('改了 2 个文件\u3000+6 −3', findRichText: true)).text.visitChildren((span) {
      if (span is TextSpan && span.text != null) spans[span.text!] = span.style?.color;
      return true;
    });
    expect(spans['+6'], c.success);
    expect(spans['−3'], c.destructive);
    Color? color(String text) => tester.widget<Text>(find.text(text)).style?.color;
    expect(color('测试 1 项未通过'), c.destructive);
    expect(color('1/2 套测试未通过'), c.destructive);
    expect(color('测试 12 项通过'), c.fg2);
    expect(color('未运行测试'), c.mutedFg);
  });

  testWidgets('點測試的結論看這一輪的結果，點「查看改动」看改動（都給這一輪提問的 key）', (tester) async {
    await tall(tester);
    final opened = <String>[];
    final changed = <String>[];
    await show(tester, chat(variants(), onResult: opened.add, onChanges: changed.add));
    await tester.tap(find.text('测试 1 项未通过'));
    expect(opened, ['u-u3']);
    expect(changed, isEmpty);
    await tester.tap(find.text('测试尚未结束'));
    expect(opened, ['u-u3', 'u-u5']);
    await tester.tap(find.text('查看改动').last);
    expect(changed, hasLength(1));
    // 沒有跑測試的那一段沒有結果可看，不能點。
    await tester.tap(find.text('未运行测试'), warnIfMissed: false);
    expect(opened, ['u-u3', 'u-u5']);
  });

  testWidgets('讀屏的名稱：測試寫結論與「查看结果」，改動寫增減的行數', (tester) async {
    await tall(tester);
    final handle = tester.ensureSemantics();
    await show(tester, chat(variants()));
    expect(label('测试 12 项通过，查看结果'), findsOneWidget);
    expect(label('1/2 套测试未通过，查看结果'), findsOneWidget);
    expect(label('这一轮新增 6 行、删除 3 行，查看改动'), findsOneWidget);
    handle.dispose();
  });

  for (final brightness in lightOnly) {
    testWidgets('六種結論（${brightness.name}）', (tester) async {
      await tall(tester);
      await show(tester, chat(variants()), brightness);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/turn_outcome_${brightness.name}.png'));
    });
  }

  group('折行的排版（TrailingWrap）', () {
    Widget box(double width, List<Widget> children) => Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: width,
          child: TrailingWrap(spacing: 10, runSpacing: 4, children: children),
        ),
      ),
    );
    const a = SizedBox(key: ValueKey('a'), width: 60, height: 20);
    const b = SizedBox(key: ValueKey('b'), width: 60, height: 30);
    const last = SizedBox(key: ValueKey('last'), width: 40, height: 20);
    Rect of(WidgetTester tester, String key) => tester.getRect(find.byKey(ValueKey(key)));

    testWidgets('放得下時一行：前面的靠左、最後一個貼右緣，上下置中', (tester) async {
      await tester.pumpWidget(box(300, const [a, b, last]));
      expect(of(tester, 'a'), const Rect.fromLTWH(0, 5, 60, 20));
      expect(of(tester, 'b'), const Rect.fromLTWH(70, 0, 60, 30));
      expect(of(tester, 'last'), const Rect.fromLTWH(260, 5, 40, 20));
      expect(tester.getSize(find.byType(TrailingWrap)), const Size(300, 30));
    });

    testWidgets('放不下時折行，最後一個仍貼右緣；沒有大小的孩子不佔間隔', (tester) async {
      await tester.pumpWidget(box(140, const [a, b, SizedBox.shrink(), last]));
      expect(of(tester, 'b'), const Rect.fromLTWH(70, 0, 60, 30));
      expect(of(tester, 'last'), const Rect.fromLTWH(100, 34, 40, 20));
      expect(tester.getSize(find.byType(TrailingWrap)), const Size(140, 54));
    });
  });
}
